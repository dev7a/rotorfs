//! Endpoint selection, partial creation, the local peer record and queue-pair
//! bring-up over made-up devices. This test binary defines librdma's device
//! and resource calls, so the static linker binds the resource module's and
//! this module's calls to these definitions and no test reaches a device.
//! They answer for the fixture the calling thread installs; with none, the
//! device list cannot be read, a queue pair that moves is a made-up
//! device's (ibv::fake), and so is an object a destructor takes.
use super::*;
use errno::{Errno, set_errno};
use std::{
    cell::Cell,
    ffi::c_void,
    slice,
    sync::{Mutex, PoisonError},
};
thread_local! { static ACTIVE: Cell<*mut Fixture> = const { Cell::new(ptr::null_mut()) }; }
/// Held by every test that creates an endpoint. The retained owner the
/// retirement case parks stays in the process-wide retirement list until
/// that case reaps it, and another creation meanwhile would reap it on a
/// thread with no fixture.
pub(crate) static CREATION: Mutex<()> = Mutex::new(());
/// Two devices: "selected", whose port carries GID 0x11…, and "other", whose
/// port carries 0x22…. `live` has a bit per handle: the two contexts, then
/// the PD, MR, send CQ, receive CQ and QP.
struct Fixture {
    devices: [ibv::ibv_device; 2],
    list: [*mut ibv::ibv_device; 3],
    contexts: [ibv::ibv_context; 2],
    tokens: [u64; 4],
    qp: ibv::ibv_qp,
    slab: *mut c_void,
    live: u32,
    opened: u32,
    closed: u32,
    lists: u32,
    freed_lists: u32,
    allocations: u32,
    /// The allocation, counted from 1 (PD, MR, send CQ, receive CQ, QP,
    /// INIT), that fails.
    fail: u32,
    fail_close: bool,
    missing_list: bool,
    /// Each RTR or RTS move: the whole record librdma received and the mask.
    transitions: Vec<(Vec<u8>, c_int)>,
    /// The transition, counted from 1, that fails with `modify_result`.
    fail_modify: usize,
    modify_result: c_int,
}
impl Fixture {
    fn new() -> Self {
        // SAFETY: integer, array and pointer records; zero is valid for each.
        let mut qp: ibv::ibv_qp = unsafe { mem::zeroed() };
        qp.qp_num = 0x123456;
        Self {
            // SAFETY: as above.
            devices: unsafe { mem::zeroed() },
            list: [ptr::null_mut(); 3],
            // SAFETY: as above.
            contexts: unsafe { mem::zeroed() },
            tokens: [0; 4],
            qp,
            slab: ptr::null_mut(),
            live: 0,
            opened: 0,
            closed: 0,
            lists: 0,
            freed_lists: 0,
            allocations: 0,
            fail: 0,
            fail_close: false,
            missing_list: false,
            transitions: Vec::new(),
            fail_modify: 0,
            modify_result: libc::EBUSY,
        }
    }
    fn context(&self, context: *mut ibv::ibv_context) -> usize {
        (0..2)
            .find(|&i| ptr::eq(&self.contexts[i], context))
            .expect("a made-up context")
    }
    fn token(&mut self, bit: usize) -> *mut c_void {
        ptr::from_mut(&mut self.tokens[bit - 2]).cast()
    }
    /// The next allocation, failing with ENOMEM when it is the chosen one.
    fn allocation(&mut self) -> bool {
        self.allocations += 1;
        let failed = self.allocations == self.fail;
        if failed {
            set_errno(Errno(libc::ENOMEM));
        }
        !failed
    }
    fn resource(&mut self, bit: usize) -> *mut c_void {
        if !self.allocation() {
            return ptr::null_mut();
        }
        assert_eq!(self.live & (1 << bit), 0);
        self.live |= 1 << bit;
        self.token(bit)
    }
    fn release(&mut self, bit: usize, handle: *mut c_void) {
        assert_eq!(handle, self.token(bit));
        assert_ne!(self.live & (1 << bit), 0);
        self.live &= !(1 << bit);
    }
}
fn active<R>(call: impl FnOnce(&mut Fixture) -> R) -> R {
    ACTIVE.with(|f| {
        assert!(!f.get().is_null(), "a fixture on this thread");
        // SAFETY: this test thread owns the stable boxed fixture; calls are
        // synchronous, never nest and never return a borrowed fixture reference.
        call(unsafe { &mut *f.get() })
    })
}
/// Runs `body` with the two devices installed on this thread, holding
/// CREATION; the allocation counted from 1 that `fail` names fails with
/// ENOMEM, the protection domain's for 1.
pub(crate) fn with_devices<R>(fail: u32, body: impl FnOnce() -> R) -> R {
    let _creation = CREATION.lock().unwrap_or_else(PoisonError::into_inner);
    let mut f = Box::new(Fixture {
        fail,
        ..Fixture::new()
    });
    ACTIVE.with(|p| p.set(ptr::from_mut(f.as_mut())));
    let result = body();
    ACTIVE.with(|p| p.set(ptr::null_mut()));
    result
}
/// The slab stays allocated, or mapped when it is shared memory (slab.rs),
/// while the queue pair or memory region can reach it.
fn slab_live(f: &Fixture) {
    // SAFETY: a size query of the slab the fixture saw registered, and
    // advice that changes nothing and fails for a range that is not mapped.
    let live = unsafe {
        libc::malloc_size(f.slab) >= BYTES || libc::madvise(f.slab, BYTES, libc::MADV_NORMAL) == 0
    };
    assert!(live);
}

#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_get_device_list(count: *mut c_int) -> *mut *mut ibv::ibv_device {
    if ACTIVE.with(|f| f.get().is_null()) {
        set_errno(Errno(libc::ENODEV));
        return ptr::null_mut();
    }
    active(|f| {
        f.lists += 1;
        // SAFETY: the caller's count output.
        unsafe { *count = 2 };
        if f.missing_list {
            set_errno(Errno(libc::ENOENT));
            return ptr::null_mut();
        }
        f.list = [&mut f.devices[0], &mut f.devices[1], ptr::null_mut()];
        f.list.as_mut_ptr()
    })
}
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_free_device_list(list: *mut *mut ibv::ibv_device) {
    active(|f| {
        // The selected context closes first; librdma allows a list to be
        // freed while a context opened from it lives on.
        assert_eq!(list, f.list.as_mut_ptr());
        assert_eq!((f.freed_lists, f.live & 1), (0, 0));
        f.freed_lists += 1;
    });
}
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_get_device_name(device: *mut ibv::ibv_device) -> *const c_char {
    active(|f| {
        if ptr::eq(&f.devices[0], device) {
            c"selected".as_ptr()
        } else {
            c"other".as_ptr()
        }
    })
}
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_open_device(device: *mut ibv::ibv_device) -> *mut ibv::ibv_context {
    active(|f| {
        let i = (0..2).find(|&i| ptr::eq(&f.devices[i], device)).unwrap();
        assert_eq!(f.live & (1 << i), 0);
        f.live |= 1 << i;
        f.opened += 1;
        ptr::from_mut(&mut f.contexts[i])
    })
}
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_close_device(context: *mut ibv::ibv_context) -> c_int {
    active(|f| {
        let i = f.context(context);
        assert_ne!(f.live & (1 << i), 0);
        if i == 1 && f.fail_close {
            return libc::EBUSY;
        }
        if i == 0 {
            assert_eq!(f.live & !3, 0);
        }
        f.closed += 1;
        f.live &= !(1 << i);
        0
    })
}
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_query_port(
    context: *mut ibv::ibv_context,
    port: u8,
    attributes: *mut ibv::ibv_port_attr,
) -> c_int {
    assert_eq!(port, 1);
    active(|f| f.context(context));
    // SAFETY: the caller's writable record.
    unsafe {
        (*attributes).state = ibv::IBV_PORT_ACTIVE;
        (*attributes).lid = 0x1234;
    }
    0
}
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_query_gid(
    context: *mut ibv::ibv_context,
    port: u8,
    index: c_int,
    gid: *mut ibv::ibv_gid,
) -> c_int {
    assert_eq!((port, index), (1, 1));
    let byte = active(|f| if f.context(context) == 0 { 0x11 } else { 0x22 });
    // SAFETY: the caller's writable GID.
    unsafe { (*gid).raw = [byte; 16] };
    0
}
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_alloc_pd(context: *mut ibv::ibv_context) -> *mut ibv::ibv_pd {
    active(|f| {
        assert_eq!(f.context(context), 0);
        f.resource(2).cast()
    })
}
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_dealloc_pd(pd: *mut ibv::ibv_pd) -> c_int {
    active(|f| {
        assert_eq!(f.live & 0b111_1000, 0);
        f.release(2, pd.cast());
        0
    })
}
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_reg_mr(
    pd: *mut ibv::ibv_pd,
    slab: *mut c_void,
    length: usize,
    access: c_int,
) -> *mut ibv::ibv_mr {
    // With no fixture on this thread, an extent of a made-up device's slab
    // (ibv::fake), which gets a key of its own.
    if ACTIVE.with(|f| f.get().is_null()) {
        assert_eq!(access, ibv::IBV_ACCESS_LOCAL_WRITE as c_int);
        return ibv::fake::extent(slab.cast(), length);
    }
    active(|f| {
        assert_eq!(pd.cast(), f.token(2));
        assert_eq!(
            (length, access),
            (BYTES, ibv::IBV_ACCESS_LOCAL_WRITE as c_int)
        );
        // SAFETY: a page size query.
        let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) } as usize;
        assert_eq!(slab as usize % page, 0);
        // SAFETY: the creation's slab, `length` readable bytes.
        let bytes = unsafe { slice::from_raw_parts(slab.cast::<u8>(), length) };
        assert!(bytes.iter().all(|&b| b == 0));
        f.slab = slab;
        f.resource(3).cast()
    })
}
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_dereg_mr(mr: *mut ibv::ibv_mr) -> c_int {
    // With no fixture on this thread, a made-up device's memory region
    // (ibv::fake), which no word ties to its device, or an extent's, which
    // goes.
    if ACTIVE.with(|f| f.get().is_null()) {
        ibv::fake::forget(mr);
        return 0;
    }
    active(|f| {
        assert_eq!(f.live & (1 << 6), 0);
        slab_live(f);
        f.release(3, mr.cast());
        0
    })
}
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_create_cq(
    context: *mut ibv::ibv_context,
    entries: c_int,
    cq_context: *mut c_void,
    channel: *mut c_void,
    vector: c_int,
) -> *mut ibv::ibv_cq {
    active(|f| {
        assert_eq!(f.context(context), 0);
        assert_eq!(
            (entries, cq_context, channel, vector),
            (ENTRIES as c_int, ptr::null_mut(), ptr::null_mut(), 0)
        );
        f.resource(if f.live & (1 << 4) == 0 { 4 } else { 5 })
            .cast()
    })
}
/// The made-up device (ibv::fake) that owns `own`, the context word of its
/// queue pair or of a completion queue: what a destructor is handed on a
/// thread with no fixture, when an owner of such a device's objects retires
/// (`fake::Device::created`).
///
/// # Safety
/// `own` is the context word of an object of a live made-up device.
unsafe fn made_up<'a>(own: *mut c_void) -> &'a ibv::fake::Device {
    // SAFETY: the caller's live device.
    unsafe { ibv::fake::Device::of(own) }
}
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_destroy_cq(cq: *mut ibv::ibv_cq) -> c_int {
    if ACTIVE.with(|f| f.get().is_null()) {
        // SAFETY: a made-up device's completion queue.
        let device = unsafe { made_up((*cq).cq_context) };
        return device.destroy(if ptr::eq(cq, &device.send) {
            ibv::fake::SEND_QUEUE
        } else {
            ibv::fake::RECEIVE_QUEUE
        });
    }
    active(|f| {
        assert_eq!(f.live & 0b100_1000, 0);
        let bit = if cq.cast() == f.token(4) { 4 } else { 5 };
        if bit == 5 {
            assert_eq!(f.live & (1 << 4), 0);
        }
        f.release(bit, cq.cast());
        0
    })
}
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_create_qp(
    pd: *mut ibv::ibv_pd,
    attributes: *mut ibv::ibv_qp_init_attr,
) -> *mut ibv::ibv_qp {
    active(|f| {
        // SAFETY: the caller's initialized attributes.
        let a = unsafe { &*attributes };
        assert_eq!(pd.cast(), f.token(2));
        assert_eq!(
            (a.send_cq.cast(), a.recv_cq.cast()),
            (f.token(4), f.token(5))
        );
        assert!(a.qp_context.is_null() && a.srq.is_null());
        assert_eq!((a.qp_type, a.sq_sig_all), (ibv::IBV_QPT_UC, 0));
        let cap = &a.cap;
        assert_eq!(
            (
                cap.max_send_wr,
                cap.max_recv_wr,
                cap.max_send_sge,
                cap.max_recv_sge,
                cap.max_inline_data
            ),
            (WORK_REQUESTS, WORK_REQUESTS, 1, 1, 0)
        );
        if !f.allocation() {
            return ptr::null_mut();
        }
        f.live |= 1 << 6;
        ptr::from_mut(&mut f.qp)
    })
}
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_destroy_qp(qp: *mut ibv::ibv_qp) -> c_int {
    if ACTIVE.with(|f| f.get().is_null()) {
        // SAFETY: a made-up device's queue pair.
        return unsafe { made_up((*qp).qp_context) }.destroy(ibv::fake::QUEUE_PAIR);
    }
    active(|f| {
        assert!(ptr::eq(&f.qp, qp) && f.live & (1 << 6) != 0);
        slab_live(f);
        f.live &= !(1 << 6);
        0
    })
}
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_query_qp(
    qp: *mut ibv::ibv_qp,
    _: *mut ibv::ibv_qp_attr,
    mask: c_int,
    initial: *mut ibv::ibv_qp_init_attr,
) -> c_int {
    // A link's capacity is read back: the queue pair grants what was asked.
    active(|f| {
        assert!(ptr::eq(&f.qp, qp) && f.live & (1 << 6) != 0);
        assert_eq!(mask, ibv::IBV_QP_CAP as c_int);
        // SAFETY: the caller's exclusive record.
        unsafe {
            (*initial).cap.max_send_wr = WORK_REQUESTS;
            (*initial).cap.max_recv_wr = WORK_REQUESTS;
        }
        0
    })
}
/// The moves of made-up queue pairs (ibv::fake) that peer proof and route
/// probe tests connect with no fixture installed on their thread: each as
/// (queue pair number, state, destination queue pair number). Each
/// succeeds, except those of a queue pair numbered REFUSED_QP, which fail
/// with EBUSY.
pub(crate) static MADE_UP_MOVES: Mutex<Vec<(u32, u32, u32)>> = Mutex::new(Vec::new());
pub(crate) const REFUSED_QP: u32 = 0x0bad;
/// INIT as creation moves to it, or an RTR or RTS move, recorded whole.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_modify_qp(
    qp: *mut ibv::ibv_qp,
    attributes: *mut ibv::ibv_qp_attr,
    mask: c_int,
) -> c_int {
    if ACTIVE.with(|f| f.get().is_null()) {
        // SAFETY: a made-up queue pair and the caller's initialized record.
        let (number, state, peer) = unsafe {
            (
                (*qp).qp_num,
                (*attributes).qp_state,
                (*attributes).dest_qp_num,
            )
        };
        MADE_UP_MOVES
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push((number, state, peer));
        return if number == REFUSED_QP { libc::EBUSY } else { 0 };
    }
    active(|f| {
        assert!(ptr::eq(&f.qp, qp));
        // SAFETY: the caller's initialized attributes.
        let a = unsafe { &*attributes };
        if a.qp_state == ibv::IBV_QPS_INIT {
            assert_eq!((a.pkey_index, a.port_num, a.qp_access_flags), (0, 1, 0));
            assert_eq!(
                mask,
                (ibv::IBV_QP_STATE
                    | ibv::IBV_QP_PKEY_INDEX
                    | ibv::IBV_QP_PORT
                    | ibv::IBV_QP_ACCESS_FLAGS) as c_int
            );
            return if f.allocation() { 0 } else { libc::ENOMEM };
        }
        assert!(f.transitions.len() < 2);
        f.transitions.push((record(a).to_vec(), mask));
        if f.transitions.len() == f.fail_modify {
            f.modify_result
        } else {
            0
        }
    })
}
/// A record's bytes, padding included.
fn record(attributes: &ibv::ibv_qp_attr) -> &[u8] {
    // SAFETY: a live record of exactly this many bytes, read only.
    unsafe {
        slice::from_raw_parts(
            ptr::from_ref(attributes).cast::<u8>(),
            size_of::<ibv::ibv_qp_attr>(),
        )
    }
}
/// A link's slab, which is all cell slots.
const DATA: usize = links::SLOTS * protocol::TLShareCellSlotBytes as usize;
const BYTES: usize = DATA;
/// A link's queues: the work requests each takes, and the entries of each
/// completion queue.
const WORK_REQUESTS: u32 = 1_020;
const ENTRIES: u32 = 68;
/// The local and remote records connect tests move a queue pair between.
fn records() -> ([u8; PEER_BYTES], [u8; PEER_BYTES]) {
    let mut local = [0u8; PEER_BYTES];
    local[10..12].copy_from_slice(&1u16.to_be_bytes());
    put_u32(&mut local, 16, 0x112233);
    let mut peer = [0u8; PEER_BYTES];
    put_u32(&mut peer, 0, protocol::TLRangePeerMagic as u32);
    put_u32(&mut peer, 4, protocol::TLRangeProtocolVersion as u32);
    peer[8..10].copy_from_slice(&0x1234u16.to_be_bytes());
    put_u32(&mut peer, 12, 0xabcdef);
    put_u32(&mut peer, 16, 0x778899);
    peer[20..36].fill(0x22);
    (local, peer)
}
/// The two moves `connect` makes toward `records()`'s peer, each whole: every
/// attribute not named is zero.
fn assert_transitions(f: &Fixture, count: usize) {
    assert_eq!(f.transitions.len(), count);
    // SAFETY: an all-integer record, for which zero is valid.
    let mut receive: ibv::ibv_qp_attr = unsafe { mem::zeroed() };
    receive.qp_state = ibv::IBV_QPS_RTR;
    receive.path_mtu = ibv::IBV_MTU_4096;
    receive.rq_psn = 0x778899;
    receive.dest_qp_num = 0xabcdef;
    receive.ah_attr.dlid = 0x1234;
    receive.ah_attr.is_global = 1;
    receive.ah_attr.port_num = 1;
    receive.ah_attr.grh.sgid_index = 1;
    receive.ah_attr.grh.hop_limit = 1;
    receive.ah_attr.grh.dgid.raw = [0x22; 16];
    assert_eq!(f.transitions[0].0, record(&receive));
    assert_eq!(
        f.transitions[0].1,
        (ibv::IBV_QP_STATE
            | ibv::IBV_QP_AV
            | ibv::IBV_QP_PATH_MTU
            | ibv::IBV_QP_DEST_QPN
            | ibv::IBV_QP_RQ_PSN) as c_int
    );
    if count == 2 {
        // SAFETY: as above.
        let mut send: ibv::ibv_qp_attr = unsafe { mem::zeroed() };
        send.qp_state = ibv::IBV_QPS_RTS;
        send.sq_psn = 0x112233;
        assert_eq!(f.transitions[1].0, record(&send));
        assert_eq!(
            f.transitions[1].1,
            (ibv::IBV_QP_STATE | ibv::IBV_QP_SQ_PSN) as c_int
        );
    }
}
#[test]
fn selection_ownership_failures_retirement_fence_and_transitions() {
    let _creation = CREATION.lock().unwrap_or_else(PoisonError::into_inner);
    let mut f = Box::new(Fixture::new());
    ACTIVE.with(|p| p.set(ptr::from_mut(f.as_mut())));
    let gid = [0x11; 16];
    // The endpoint of the end that makes a link, on the named device.
    let create = || super::create_link(c"selected", &gid);
    for fault in 0..=6 {
        assert_eq!(resources::RotorFSReapRDMAResources().remaining, 0);
        *f = Fixture {
            fail: fault,
            ..Fixture::new()
        };
        let result = create();
        assert_eq!(f.opened, 2);
        if fault == 0 {
            assert_eq!((result.error, result.stage), (0, 0));
            assert!(!result.created.owner.is_null());
            let view = result.created.view;
            assert_eq!((view.data_bytes, view.slab_bytes), (DATA, BYTES));
            // SAFETY: static fixture name remains valid while the device list is owned.
            assert_eq!(unsafe { CStr::from_ptr(result.name) }, c"selected");
            assert_eq!(
                (u32_at(&result.peer, 0), u32_at(&result.peer, 4)),
                (
                    protocol::TLRangePeerMagic as u32,
                    protocol::TLRangeProtocolVersion as u32
                )
            );
            assert_eq!(
                (u16_at(&result.peer, 8), u16_at(&result.peer, 10)),
                (0x1234, 1)
            );
            assert_eq!(u32_at(&result.peer, 12), 0x123456);
            assert!(u32_at(&result.peer, 16) < 0x00ff_ffff);
            assert_eq!(&result.peer[20..36], &gid);
            assert_eq!((f.closed, f.freed_lists), (1, 0));
            assert_eq!(view.slab, f.slab);
            assert_eq!(
                // SAFETY: sole owner; no outstanding CPU/DMA borrowers.
                unsafe { resources::RotorFSDestroyRDMAOwner(result.created.owner) }.remaining,
                0
            );
        } else {
            assert_eq!((result.error, result.stage), (libc::EIO, 5));
            assert!(result.created.owner.is_null() && result.name.is_null());
            assert_eq!(
                (result.created.error, result.created.stage),
                (libc::ENOMEM, [3, 4, 5, 6, 7, 9][fault as usize - 1])
            );
            assert_eq!(result.created.view.slab_bytes, 0);
        }
        assert_eq!((f.closed, f.live, f.freed_lists), (2, 0, 1));
    }
    *f = Fixture::new();
    f.missing_list = true;
    let result = create();
    assert_eq!(
        (result.error, result.stage, f.opened, f.freed_lists),
        (libc::EIO, 2, 0, 0)
    );
    // The retained owner below parks in the process-wide retirement list
    // until the reap: any endpoint creation in this process meanwhile fails
    // with EBUSY. Every other test that creates an endpoint holds CREATION.
    *f = Fixture {
        fail_close: true,
        ..Fixture::new()
    };
    let result = create();
    assert_eq!((result.error, result.stage), (libc::EBUSY, 5));
    assert_eq!(
        (
            result.created.error,
            result.created.stage,
            result.created.retained
        ),
        (libc::EBUSY, 0, 1)
    );
    assert!(result.created.owner.is_null());
    assert_eq!((f.live, f.closed, f.allocations), (2, 1, 0));
    let lists = f.lists;
    assert_eq!(create().stage, 1);
    assert_eq!(super::create_server(&gid, true).stage, 1);
    assert_eq!(f.lists, lists);
    assert_eq!(resources::RotorFSReapRDMAResources().remaining, 1);
    f.fail_close = false;
    assert_eq!(resources::RotorFSReapRDMAResources().remaining, 0);
    assert_eq!((f.live, f.closed), (0, 2));
    let (local, mut peer) = records();
    for fault in 0..=2 {
        f.transitions.clear();
        f.fail_modify = fault;
        // SAFETY: the fixture's queue pair, exclusively this test's.
        let result = unsafe { connect(&mut f.qp, &local, &peer) };
        assert_eq!(
            result,
            match fault {
                0 => Ok(()),
                1 => Err(Refusal::Receive(libc::EBUSY)),
                _ => Err(Refusal::Send(libc::EBUSY)),
            }
        );
        if let Err(refusal) = result {
            assert_eq!(
                (refusal.lane_error(), refusal.error()),
                (libc::EIO, libc::EBUSY)
            );
            assert!(
                refusal
                    .message()
                    .to_bytes()
                    .windows(3)
                    .any(|s| s == if fault == 1 { b"RTR" } else { b"RTS" })
            );
        }
        assert_transitions(&f, if fault == 1 { 1 } else { 2 });
    }
    f.transitions.clear();
    f.fail_modify = 1;
    f.modify_result = -1;
    // SAFETY: as above.
    let refusal = unsafe { connect(&mut f.qp, &local, &peer) }.unwrap_err();
    assert_eq!(
        (refusal.lane_error(), refusal.error()),
        (libc::EIO, libc::EIO)
    );
    f.transitions.clear();
    peer[4..8].fill(0);
    // SAFETY: a malformed record is refused before the queue pair changes.
    let refusal = unsafe { connect(&mut f.qp, &local, &peer) }.unwrap_err();
    assert_eq!((refusal, f.transitions.len()), (Refusal::Peer, 0));
    // Creation through the export reports each step's own errno, and
    // connecting its queue pair as the peer proof does gives the transition's
    // own result with its diagnostic.
    *f = Fixture::new();
    let config = |name: *const c_char, gid: *const u8| NativeConfig {
        name,
        gid,
        slab_bytes: BYTES,
        data_bytes: DATA,
        work_requests: WORK_REQUESTS,
        entries: ENTRIES,
    };
    // SAFETY: a complete record with a static name and GID.
    let setup = unsafe { RotorFSCreateEndpoint(&config(c"selected".as_ptr(), gid.as_ptr())) };
    assert_eq!((setup.error, setup.stage), (0, 0));
    assert_eq!(
        (setup.created.view.slab_bytes, setup.created.view.data_bytes),
        (BYTES, DATA)
    );
    assert_eq!(u32_at(&setup.peer, 12), 0x123456);
    let (local, peer) = records();
    // SAFETY: the new owner's queue pair, in INIT and exclusively this test's.
    unsafe { connect(setup.created.view.qp, &local, &peer) }.unwrap();
    assert_transitions(&f, 2);
    f.transitions.clear();
    f.fail_modify = 2;
    f.modify_result = libc::EAGAIN;
    // SAFETY: as above.
    let refusal = unsafe { connect(setup.created.view.qp, &local, &peer) }.unwrap_err();
    assert_eq!(
        (refusal.error(), refusal.message()),
        (libc::EAGAIN, c"QP transition to RTS failed")
    );
    assert_transitions(&f, 2);
    // SAFETY: sole owner; no outstanding borrowers.
    let retired = unsafe { resources::RotorFSDestroyRDMAOwner(setup.created.owner) };
    assert_eq!(retired.remaining, 0);
    *f = Fixture {
        fail: 1,
        ..Fixture::new()
    };
    // SAFETY: as above.
    let setup = unsafe { RotorFSCreateEndpoint(&config(c"selected".as_ptr(), gid.as_ptr())) };
    assert_eq!(
        (setup.error, setup.stage, setup.created.stage),
        (libc::ENOMEM, 5, 3)
    );
    f.missing_list = true;
    // SAFETY: as above.
    let setup = unsafe { RotorFSCreateEndpoint(&config(ptr::null(), gid.as_ptr())) };
    assert_eq!((setup.error, setup.stage), (libc::ENOENT, 2));
    // SAFETY: a null record and a record naming no device are refused
    // before anything is read.
    unsafe {
        assert_eq!(RotorFSCreateEndpoint(ptr::null()).error, libc::EINVAL);
        let mut overlong = config(c"selected".as_ptr(), gid.as_ptr());
        overlong.data_bytes = BYTES + 1;
        assert_eq!(RotorFSCreateEndpoint(&overlong).stage, 4);
        assert_eq!(
            RotorFSCreateEndpoint(&config(ptr::null(), ptr::null())).stage,
            4
        );
    }
    assert_eq!(f.lists, 2);
    ACTIVE.with(|p| p.set(ptr::null_mut()));
}

/// A route proof's endpoint for an access query: its two frames and nothing
/// else, a work request for each on either queue, and the capacity read
/// back.
#[test]
fn a_route_proof_takes_two_frames() {
    let gid = [0x11; 16];
    let config = proof_geometry(&gid);
    assert_eq!((config.name, config.gid), (None, Some(&gid)));
    assert_eq!((config.slab_bytes, config.data_bytes), (8_192, 8_192));
    assert_eq!((config.work_requests, config.entries), (2, 10));
}

/// A server lane's endpoint: a slab of 524 cell slots and nothing else,
/// 17 work requests on each queue for each of the 60 receives the lane
/// keeps posted, eight more completion entries than those receives, and
/// the capacity read back, on the device that carries the route's GID. The
/// slab is sized for the channels of a link, those of the sessions it
/// serves and those of the folders mounted through it, and the queues are
/// not: they carry the same receives and SENDs however many channels share
/// them.
#[test]
fn a_server_lane_takes_the_cell_geometry() {
    let gid = [0x11; 16];
    let config = server_geometry(&gid);
    assert_eq!((config.name, config.gid), (None, Some(&gid)));
    assert_eq!(
        (config.slab_bytes, config.data_bytes),
        (600 * 69_632, 41_779_200)
    );
    assert_eq!((config.work_requests, config.entries), (1_020, 68));
}

/// The end that makes a link takes the geometry of the server's end of one,
/// on the device it names and that device's route.
#[test]
fn a_links_maker_takes_the_servers_geometry_on_the_named_device() {
    let gid = [0x11; 16];
    let (made, served) = (link_geometry(c"selected", &gid), server_geometry(&gid));
    assert_eq!((made.name, made.gid), (Some(c"selected"), Some(&gid)));
    assert_eq!(
        (made.slab_bytes, made.data_bytes),
        (served.slab_bytes, served.data_bytes)
    );
    assert_eq!(
        (made.work_requests, made.entries),
        (served.work_requests, served.entries)
    );
}

/// A peer proof's and a route probe's endpoint: every slot data, one work
/// request per frame of each slot on each queue, eight more completion
/// entries than slots, and the capacity read back. The device must carry the
/// name, and the GID when one is given: a name and GID of two different
/// devices, or either alone that no device carries, select nothing.
#[test]
fn helper_endpoints_take_their_geometry_on_the_exact_device_and_route() {
    for (message, depth, slab, work_requests, entries) in [
        (4096, 1, 4096, 1, 9),
        (4096, 2, 8192, 2, 10),
        (4097, 2, 8194, 4, 10),
    ] {
        let config = helper_geometry(c"selected", None, message, depth).unwrap();
        assert_eq!(
            (
                config.slab_bytes,
                config.data_bytes,
                config.work_requests,
                config.entries,
            ),
            (slab, slab, work_requests, entries)
        );
    }
    assert!(helper_geometry(c"selected", None, 4096, u32::MAX).is_none());
    let selected = [0x11; 16];
    let other = [0x22; 16];
    // Each case starts from fresh devices whose protection domain, which
    // asserts it is the selected device's, fails; every context selection
    // opened is closed again.
    let create = |name: &CStr, gid: Option<&[u8; 16]>| {
        active(|f| {
            *f = Fixture {
                fail: 1,
                ..Fixture::new()
            }
        });
        let setup = create_helper(name, gid, 4096, 2);
        active(|f| assert_eq!((f.live, f.opened), (0, f.closed)));
        assert!(setup.created.owner.is_null());
        (
            setup.error,
            setup.stage,
            setup.created.error,
            setup.created.stage,
        )
    };
    with_devices(1, || {
        let stopped = (libc::ENOMEM, 5, libc::ENOMEM, 3);
        assert_eq!(create(c"selected", None), stopped);
        assert_eq!(create(c"selected", Some(&selected)), stopped);
        for (name, gid) in [
            (c"other", Some(&selected)),
            (c"selected", Some(&other)),
            (c"missing", None),
            (c"missing", Some(&selected)),
        ] {
            assert_eq!(create(name, gid), (libc::ENODEV, 3, 0, 0));
        }
        assert_eq!(create(c"selected", Some(&[0; 16])), (libc::EINVAL, 4, 0, 0));
    });
}

/// A peer proof's or route probe's endpoint fails with ENOMEM only when its
/// device refused the queue pair itself with ENOMEM, which is how a port
/// says that its queue pairs are taken: the probe's host answers that error
/// alone by connecting the folder over a slower route. Another step of the
/// creation that fails with ENOMEM, here the protection domain's, is
/// ENOBUFS, and the same rule is the link's (`creation_error`).
#[test]
fn a_helpers_endpoint_is_enomem_only_for_a_refused_queue_pair() {
    with_devices(1, || {
        // The creation reports the step's own errno.
        let setup = create_helper(c"selected", None, 4096, 2);
        assert_eq!(
            (setup.error, setup.created.error, setup.created.stage),
            (libc::ENOMEM, libc::ENOMEM, 3)
        );
        active(|f| {
            *f = Fixture {
                fail: 1,
                ..Fixture::new()
            }
        });
        let opened = crate::helper::Endpoint::open(c"selected", None, 4096, 2);
        assert_eq!(opened.err(), Some(libc::ENOBUFS));
        active(|f| assert_eq!((f.live, f.opened), (0, f.closed)));
    });
    // What a creation that fails at each step reports, as a helper's
    // creation does, with the step's own errno.
    let failed = |error: c_int, stage: u32| Setup {
        error,
        stage: 5,
        created: resources::Created {
            error,
            stage,
            ..resources::Created::default()
        },
        ..Setup::default()
    };
    for stage in [1, 3, 4, 5, 6, 8, 9] {
        assert_eq!(creation_error(&failed(libc::ENOMEM, stage)), libc::ENOBUFS);
        assert_eq!(creation_error(&failed(libc::EBUSY, stage)), libc::EBUSY);
    }
    assert_eq!(
        creation_error(&failed(libc::ENOMEM, QUEUE_PAIR_STAGE)),
        libc::ENOMEM
    );
    assert_eq!(
        creation_error(&failed(libc::EBUSY, QUEUE_PAIR_STAGE)),
        libc::EBUSY
    );
    assert_eq!(elsewhere(libc::ENOMEM), libc::ENOBUFS);
    assert_eq!(elsewhere(libc::EIO), libc::EIO);
}
