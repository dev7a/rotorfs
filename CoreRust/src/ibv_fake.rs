//! Made-up verbs objects for the library's tests: a context whose ops are a
//! test's own functions, with a queue pair, a memory region and two
//! completion queues on it, linked as librdma links the ones it hands out.
//! Production code posts and polls them through the SDK's inline dispatch
//! (ibv.rs), so a test sees each unchained work request and each poll. A
//! device made with `calls` routes them to functions shaped like a verbs
//! callback table's post and poll instead, so a model written against that
//! shape needs no change.
use super::*;
use crate::{queue, resources};
use std::{mem, ptr};

pub(crate) type PostSend =
    unsafe extern "C" fn(*mut ibv_qp, *mut ibv_send_wr, *mut *mut ibv_send_wr) -> c_int;
pub(crate) type PostRecv =
    unsafe extern "C" fn(*mut ibv_qp, *mut ibv_recv_wr, *mut *mut ibv_recv_wr) -> c_int;
pub(crate) type PollCq = unsafe extern "C" fn(*mut ibv_cq, c_int, *mut ibv_wc) -> c_int;

/// A model's post and poll: `post(native, send, bytes, length, id)` for one
/// work request, and `poll(queue, limit, records)` for one poll of the
/// completion queue a device names `queue`.
pub(crate) struct Calls {
    pub(crate) post: unsafe extern "C" fn(*mut c_void, bool, *mut u8, u32, u64) -> c_int,
    pub(crate) poll: unsafe extern "C" fn(*mut c_void, c_int, *mut c_void) -> c_int,
}

/// One made-up context and its objects. Boxed: the objects point at the
/// context, and the device's queue pair and completion queues point back at
/// the device through their own context words. Its queue's posts load its
/// `fence`.
pub(crate) struct Device {
    pub(crate) context: ibv_context,
    pub(crate) qp: ibv_qp,
    pub(crate) mr: ibv_mr,
    pub(crate) send: ibv_cq,
    pub(crate) receive: ibv_cq,
    /// What `calls` receives as the poster, and as each queue.
    pub(crate) native: *mut c_void,
    pub(crate) send_tag: *mut c_void,
    pub(crate) receive_tag: *mut c_void,
    pub(crate) calls: Option<&'static Calls>,
    pub(crate) fence: crate::fence::Fence,
}
// SAFETY: a device is plain data its test shares deliberately: the model
// behind its functions serializes whatever they touch.
unsafe impl Send for Device {}
// SAFETY: as above.
unsafe impl Sync for Device {}
impl Device {
    /// A device whose ops are these functions, and whose memory region has
    /// this key.
    pub(crate) fn new(
        post_send: PostSend,
        post_recv: PostRecv,
        poll_cq: PollCq,
        lkey: u32,
    ) -> Box<Self> {
        // SAFETY: raw pointers, integers, optional functions, pthread
        // records and an unset fence, for each of which zero is valid.
        let mut device: Box<Self> = Box::new(unsafe { mem::zeroed() });
        device.context.ops.post_send = Some(post_send);
        device.context.ops.post_recv = Some(post_recv);
        device.context.ops.poll_cq = Some(poll_cq);
        let context = &raw mut device.context;
        let own = (&raw mut *device).cast::<c_void>();
        device.qp.context = context;
        device.qp.qp_context = own;
        for queue in [&mut device.send, &mut device.receive] {
            queue.context = context;
            queue.cq_context = own;
        }
        device.mr.lkey = lkey;
        device
    }
    /// A device that hands each work request and poll to `calls`, as the
    /// poster `native` and the queues `send` and `receive`.
    pub(crate) fn with_calls(
        calls: &'static Calls,
        native: *mut c_void,
        send: *mut c_void,
        receive: *mut c_void,
    ) -> Box<Self> {
        let mut device = Self::new(call_send, call_receive, call_poll, 0x5eed);
        device.calls = Some(calls);
        device.native = native;
        device.send_tag = send;
        device.receive_tag = receive;
        device
    }
    /// The device that owns this queue pair or completion queue context.
    ///
    /// # Safety
    /// `own` is the context word of one of a live device's objects.
    pub(crate) unsafe fn of<'a>(own: *mut c_void) -> &'a Self {
        // SAFETY: the caller's live device.
        unsafe { &*own.cast::<Self>() }
    }
    /// The device's objects as an owner's view lends them, over `slab`.
    pub(crate) fn view(
        &mut self,
        slab: *mut u8,
        slab_bytes: usize,
        data_bytes: usize,
    ) -> resources::Resources {
        resources::Resources {
            qp: &raw mut self.qp,
            mr: &raw mut self.mr,
            send: &raw mut self.send,
            receive: &raw mut self.receive,
            slab: slab.cast(),
            slab_bytes,
            data_bytes,
            ..resources::Resources::default()
        }
    }
    /// The queue production code builds from that view, behind the
    /// device's fence.
    pub(crate) fn queue(
        &mut self,
        slab: *mut u8,
        slab_bytes: usize,
        data_bytes: usize,
        message_bytes: u32,
    ) -> queue::Queue {
        let view = self.view(slab, slab_bytes, data_bytes);
        // SAFETY: the device's own live memory region and boxed fence.
        unsafe { queue::Queue::new(&view, message_bytes, &self.fence) }
    }
}

/// The one scatter entry of an unchained work request, checked: (address,
/// length, key).
///
/// # Safety
/// `entries` and `list` are what a work request carries.
unsafe fn entry(next: bool, entries: c_int, list: *mut ibv_sge) -> (*mut u8, u32, u32) {
    assert!(!next, "an unchained work request");
    assert_eq!(entries, 1, "one scatter entry");
    // SAFETY: the request's live entry.
    let entry = unsafe { &*list };
    (
        ptr::with_exposed_provenance_mut(entry.addr as usize),
        entry.length,
        entry.lkey,
    )
}
/// A SEND as production code posts one: (address, length, key, work ID).
///
/// # Safety
/// `wr` is the request a post received.
pub(crate) unsafe fn send_of(wr: *const ibv_send_wr) -> (*mut u8, u32, u32, u64) {
    // SAFETY: the caller's live request.
    let wr = unsafe { &*wr };
    assert_eq!(wr.opcode, IBV_WR_SEND);
    assert_eq!(wr.send_flags, IBV_SEND_SIGNALED, "every SEND is signaled");
    assert!(wr.imm_data == 0 && wr.wr == [0; 4] && wr.qp_type == 0 && wr.bind_mw == [0; 6]);
    // SAFETY: as above.
    let (bytes, length, key) = unsafe { entry(!wr.next.is_null(), wr.num_sge, wr.sg_list) };
    (bytes, length, key, wr.wr_id)
}
/// A receive as production code posts one: (address, length, key, work ID).
///
/// # Safety
/// `wr` is the request a post received.
pub(crate) unsafe fn receive_of(wr: *const ibv_recv_wr) -> (*mut u8, u32, u32, u64) {
    // SAFETY: the caller's live request.
    let wr = unsafe { &*wr };
    // SAFETY: as above.
    let (bytes, length, key) = unsafe { entry(!wr.next.is_null(), wr.num_sge, wr.sg_list) };
    (bytes, length, key, wr.wr_id)
}
/// Writes record `index` of a poll's output: its opcode, work ID and length,
/// then its status. librdma defines only the status of a failed record, and
/// production code reads nothing else of one; a failed record here carries
/// the other members too, as a valid one would, so that only its status
/// can refuse it.
///
/// # Safety
/// `records` is a poll's output with room for `index + 1` records.
pub(crate) unsafe fn complete(
    records: *mut ibv_wc,
    index: usize,
    status: u32,
    opcode: u32,
    id: u64,
    length: u32,
) {
    // SAFETY: the caller's record.
    unsafe {
        let record = records.add(index);
        (&raw mut (*record).opcode).write(opcode);
        (&raw mut (*record).wr_id).write(id);
        (&raw mut (*record).byte_len).write(length);
        (&raw mut (*record).status).write(status);
    }
}

unsafe extern "C" fn call_send(
    qp: *mut ibv_qp,
    wr: *mut ibv_send_wr,
    bad: *mut *mut ibv_send_wr,
) -> c_int {
    // SAFETY: a device's queue pair and the request posted on it.
    let (device, (bytes, length, key, id)) = unsafe { (Device::of((*qp).qp_context), send_of(wr)) };
    assert_eq!(key, device.mr.lkey, "the slab's key");
    // SAFETY: the model's post, given what the request names.
    let result = unsafe { (device.calls.unwrap().post)(device.native, true, bytes, length, id) };
    if result != 0 {
        // SAFETY: the caller's bad-request output.
        unsafe { *bad = wr };
    }
    result
}
unsafe extern "C" fn call_receive(
    qp: *mut ibv_qp,
    wr: *mut ibv_recv_wr,
    bad: *mut *mut ibv_recv_wr,
) -> c_int {
    // SAFETY: a device's queue pair and the request posted on it.
    let (device, (bytes, length, key, id)) =
        unsafe { (Device::of((*qp).qp_context), receive_of(wr)) };
    assert_eq!(key, device.mr.lkey, "the slab's key");
    // SAFETY: the model's post, given what the request names.
    let result = unsafe { (device.calls.unwrap().post)(device.native, false, bytes, length, id) };
    if result != 0 {
        // SAFETY: the caller's bad-request output.
        unsafe { *bad = wr };
    }
    result
}
unsafe extern "C" fn call_poll(cq: *mut ibv_cq, limit: c_int, records: *mut ibv_wc) -> c_int {
    // SAFETY: a device's completion queue.
    let device = unsafe { Device::of((*cq).cq_context) };
    let queue = if ptr::eq(cq, &device.send) {
        device.send_tag
    } else {
        device.receive_tag
    };
    // SAFETY: the model's poll, given the caller's output.
    unsafe { (device.calls.unwrap().poll)(queue, limit, records.cast()) }
}
