//! Verbs posts and polls for links (cells/link.rs), and the route proof's
//! waits. Posts and polls go straight to the queue pair's and completion
//! queue's own provider calls (ibv.rs); polls fill SDK-layout stack records
//! directly: no allocation or conversion pass per poll. A runtime's
//! backend, chosen where it is made, decides only how a post reaches its
//! queue pair. A link's goes through its own queue::Queue, which maps a
//! failure to errno (`Runtime::direct`). The other posts on the queue pair
//! and key read from an RDMA owner's view and returns the provider's result
//! as it is (`Runtime::new`): no queue pair of the product posts through
//! it. A reader's lane, which has no queue pair, makes a runtime this way
//! over a context with no view, for the checks of its stop flag, fence
//! and control (cells/port_io.rs), and the tests' client ends post through
//! it. Each backend is its own instantiation: neither path tests which it
//! is per post. Either way a post loads the lane's fence (fence::Fence)
//! once and is refused with ENOTCONN once it is set. A failed poll, an
//! error completion, a wait that sees the lane's control end and, on a
//! link, a queue pair whose state reads ERR set it. A wait loads the fence
//! only at its liveness checks.
use crate::{fence::Fence, ibv, protocol, queue, resources};
use std::{
    ffi::{c_int, c_void},
    mem::{MaybeUninit, offset_of},
    ptr,
    sync::atomic::{AtomicBool, Ordering},
};
/// One queue pair, slab and control as posts and polls borrow them. A
/// link's `native` is the queue::Queue it posts on, and `send` and
/// `receive` are its completion queues. A reader's lane has no queue pair:
/// its `native` and queues are null, its slab is its region's, and its
/// fence is its worker's. `fence` is live as long as the context.
pub struct Context {
    pub(crate) native: *mut c_void,
    pub(crate) send: *mut c_void,
    pub(crate) receive: *mut c_void,
    pub(crate) slab: *mut u8,
    pub(crate) data: usize,
    pub(crate) slab_bytes: usize,
    pub(crate) slot: u32,
    pub(crate) stop: *const AtomicBool,
    pub(crate) control: *const crate::control::Control,
    pub(crate) fence: *const Fence,
}
/// One completion record as a poll fills it: the SDK's layout, uninitialized
/// until a poll returns it.
#[repr(C, align(8))]
pub(crate) struct Completion {
    bytes: [MaybeUninit<u8>; size_of::<ibv::ibv_wc>()],
}
impl Completion {
    pub(crate) fn empty() -> Self {
        Self {
            bytes: [MaybeUninit::uninit(); size_of::<ibv::ibv_wc>()],
        }
    }
    unsafe fn field(&self, offset: usize) -> u32 {
        // SAFETY: accessor is called only for an initialized SDK field after a bounded positive poll.
        unsafe { ptr::read_unaligned(self.bytes.as_ptr().cast::<u8>().add(offset).cast::<u32>()) }
    }
    /// Whether the record's status is success: the one member every
    /// returned record defines.
    unsafe fn succeeded(&self) -> bool {
        // SAFETY: a record a poll returned, whose status it set.
        unsafe { self.field(offset_of!(ibv::ibv_wc, status)) == ibv::IBV_WC_SUCCESS }
    }
    pub(crate) unsafe fn id(&self) -> u64 {
        // SAFETY: successful CQ record initializes wr_id; its SDK offset and width are in
        // ibv::LAYOUT, which the gate's verbs layout oracle checks against the SDK.
        unsafe {
            ptr::read_unaligned(
                self.bytes
                    .as_ptr()
                    .cast::<u8>()
                    .add(offset_of!(ibv::ibv_wc, wr_id))
                    .cast::<u64>(),
            )
        }
    }
    unsafe fn valid(&self, opcode: u32, bit: bool, length: Option<u32>, id: Option<u64>) -> bool {
        // SAFETY: status is valid on every returned record; other fields are read
        // only on success, and byte_len only for operations that define it.
        unsafe {
            if self.field(offset_of!(ibv::ibv_wc, status)) != ibv::IBV_WC_SUCCESS {
                return false;
            }
            let actual = self.field(offset_of!(ibv::ibv_wc, opcode));
            (if bit {
                actual & opcode != 0
            } else {
                actual == opcode
            }) && length.is_none_or(|n| self.field(offset_of!(ibv::ibv_wc, byte_len)) == n)
                && id.is_none_or(|n| self.id() == n)
        }
    }
}
pub(crate) const TIMEOUT: f64 = 10.0;
/// What a lane's wait finds on its control channel.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Channel {
    Open,
    /// Bytes nobody asked for: no request on the lane expects a TLS reply.
    Unsolicited,
    /// EOF or an error: the wait fails after one more turn finds nothing.
    Closed,
}
/// How a runtime posts one work request, given its context's native pointer.
pub(crate) trait Backend: Copy {
    /// Posts it, or refuses it with ENOTCONN, without posting, once the
    /// lane's fence is set.
    ///
    /// # Safety
    /// The range lies in the registered slab and stays live through its DMA
    /// or the queue pair's retirement.
    unsafe fn post(
        self,
        native: *mut c_void,
        send: bool,
        bytes: *mut u8,
        length: u32,
        id: u64,
    ) -> c_int;
    /// The queue pair it posts on, or null without one.
    ///
    /// # Safety
    /// `native` is the context's.
    unsafe fn qp(self, native: *mut c_void) -> *mut ibv::ibv_qp;
}
/// A queue pair and its memory region's key, which registration fixed,
/// read from an RDMA owner's view when the runtime is made, or none for a
/// context with no view, and the lane's fence. The provider's result
/// returns as it is.
#[derive(Clone, Copy)]
pub(crate) struct Client {
    qp: *mut ibv::ibv_qp,
    lkey: u32,
    fence: *const Fence,
}
impl Backend for Client {
    #[inline]
    unsafe fn post(
        self,
        _: *mut c_void,
        send: bool,
        bytes: *mut u8,
        length: u32,
        id: u64,
    ) -> c_int {
        // SAFETY: the caller's registered range on the view's live queue
        // pair, and the context's live fence.
        unsafe {
            let fence = &*self.fence;
            if send {
                queue::send(self.qp, self.lkey, fence, bytes, length, id)
            } else {
                queue::receive(self.qp, self.lkey, fence, bytes, length, id)
            }
        }
    }
    unsafe fn qp(self, _: *mut c_void) -> *mut ibv::ibv_qp {
        self.qp
    }
}
/// A link's own queue pair: `native` is its queue::Queue, which carries
/// the link's fence.
#[derive(Clone, Copy)]
pub(crate) struct Direct;
impl Backend for Direct {
    #[inline]
    unsafe fn post(
        self,
        native: *mut c_void,
        send: bool,
        bytes: *mut u8,
        length: u32,
        id: u64,
    ) -> c_int {
        // SAFETY: the context names its live queue; the range is the caller's.
        unsafe { (*native.cast::<queue::Queue>()).post(send, bytes, length, id) }
    }
    unsafe fn qp(self, native: *mut c_void) -> *mut ibv::ibv_qp {
        // SAFETY: the context names its live queue.
        unsafe { (*native.cast::<queue::Queue>()).qp }
    }
}
pub(crate) struct Runtime<'a, B: Backend = Client> {
    pub(crate) c: &'a Context,
    backend: B,
}
impl Runtime<'_> {
    /// A runtime on the queue pair of the RDMA owner's view its context
    /// names, or on none when the context names no view, as a reader's
    /// lane's does.
    pub(crate) unsafe fn new(context: *const Context) -> Self {
        // SAFETY: retained immutable context and native resources through
        // the whole entrypoint.
        let c = unsafe { &*context };
        // SAFETY: the context's view, or null, whose memory region stays
        // registered while its owner lives.
        let view = unsafe { c.native.cast::<resources::Resources>().as_ref() };
        Self {
            c,
            backend: Client {
                qp: view.map_or(ptr::null_mut(), |view| view.qp),
                // SAFETY: as above.
                lkey: view
                    .and_then(|view| unsafe { view.mr.as_ref() })
                    .map_or(0, |region| region.lkey),
                fence: c.fence,
            },
        }
    }
}
impl Runtime<'_, Direct> {
    /// A link's runtime, on its own queue pair.
    pub(crate) unsafe fn direct(context: *const Context) -> Self {
        Self {
            // SAFETY: retained immutable context, whose native pointer names
            // the lane's live queue, through the whole entrypoint.
            c: unsafe { &*context },
            backend: Direct,
        }
    }
}
impl<B: Backend> Runtime<'_, B> {
    pub(crate) fn stopped(&self) -> bool {
        // SAFETY: flag is null or live atomic storage retained by the reader worker.
        !self.c.stop.is_null() && unsafe { (*self.c.stop).load(Ordering::Acquire) }
    }
    fn fence_ref(&self) -> &Fence {
        // SAFETY: the context's fence lives as long as the context.
        unsafe { &*self.c.fence }
    }
    /// Fences the lane: nothing posts on its queue pair again.
    pub(crate) fn fence(&self) {
        self.fence_ref().set();
    }
    pub(crate) fn fenced(&self) -> bool {
        self.fence_ref().is_set()
    }
    /// Whether the lane's queue pair's state reads ERR, which fences it. Only
    /// the thread that polls the lane's CQs reads the state (queue::errored).
    pub(crate) fn errored(&self) -> bool {
        // SAFETY: the context's native pointer.
        let qp = unsafe { self.backend.qp(self.c.native) };
        // SAFETY: the context's live queue pair, polled by this thread alone.
        if !qp.is_null() && unsafe { queue::errored(qp) } {
            self.fence();
            return true;
        }
        false
    }
    /// The raw monotonic clock, which every completion deadline uses.
    pub(crate) fn now(&self) -> f64 {
        queue::monotonic()
    }
    /// The lane's control, checked from a lane's wait. `inspect` reports
    /// EOF as pending too, so `open` decides first.
    pub(crate) fn live(&self) -> Channel {
        let probe = self.control();
        if !probe.open {
            Channel::Closed
        } else if probe.pending {
            Channel::Unsolicited
        } else {
            Channel::Open
        }
    }
    /// A wait that saw the control end fails as transport loss, and fences
    /// the lane.
    pub(crate) fn lost(&self) -> c_int {
        self.fence();
        // SAFETY: the reader binds its own fixed control for this operation.
        if let Some(control) = unsafe { self.c.control.as_ref() } {
            control.mark_failed();
        }
        libc::ECONNRESET
    }
    fn control(&self) -> crate::control::Probe {
        // SAFETY: the reader binds its own fixed control, retained for this whole
        // operation. Inspection leases the socket around the actual native poll.
        unsafe { self.c.control.as_ref() }.map_or(
            crate::control::Probe {
                open: false,
                pending: true,
                error: libc::ECANCELED,
            },
            |control| control.inspect(),
        )
    }
    /// Whether a wait ends: its lane stopped or `deadline` passed.
    fn expired(&self, deadline: f64) -> bool {
        self.stopped() || self.now() >= deadline
    }
    /// expired(), or the lane fenced: a wait's check once in many empty
    /// polls (queue::CHECK_POLLS), so a fenced lane's wait ends within that
    /// many polls while the polls in between load nothing more.
    pub(crate) fn ended(&self, deadline: f64) -> bool {
        self.expired(deadline) || self.fenced()
    }
    pub(crate) fn range(&self, offset: usize, length: usize, bound: usize) -> Option<*mut u8> {
        if self.c.slab.is_null()
            || bound > self.c.slab_bytes
            || bound > isize::MAX as usize
            || offset > bound
            || length > bound - offset
        {
            return None;
        }
        // SAFETY: native allocation covers slab_bytes, checked subrange within it.
        Some(unsafe { self.c.slab.add(offset) })
    }
    /// Posts one work request: zero, the provider's refusal, or ENOTCONN,
    /// without posting, once the lane is fenced.
    pub(crate) fn post(&self, send: bool, bytes: *mut u8, length: u32, id: u64) -> c_int {
        // SAFETY: checked registered range remains live through DMA/completion or teardown.
        unsafe { self.backend.post(self.c.native, send, bytes, length, id) }
    }
    /// One poll of `queue`. A failed poll fences the lane.
    pub(crate) fn poll(
        &self,
        queue: *mut c_void,
        values: &mut [Completion],
        limit: usize,
    ) -> Result<usize, ()> {
        // SAFETY: the context's live CQ, polled by this thread alone. Stack
        // storage is aligned and has exactly the SDK stride; the provider
        // writes at most limit records and retains no pointer. Padding stays unread.
        let found =
            unsafe { ibv::poll_cq(queue.cast(), limit as c_int, values.as_mut_ptr().cast()) };
        if found < 0 || found as usize > limit {
            self.fence();
            Err(())
        } else {
            Ok(found as usize)
        }
    }
    /// Whether `value` is a successful completion of this shape
    /// (Completion::valid). An error completion fences the lane.
    ///
    /// # Safety
    /// `value` is a record a poll returned.
    #[inline]
    pub(crate) unsafe fn valid(
        &self,
        value: &Completion,
        opcode: u32,
        bit: bool,
        length: Option<u32>,
        id: Option<u64>,
    ) -> bool {
        // SAFETY: the caller's returned record.
        if unsafe { value.valid(opcode, bit, length, id) } {
            return true;
        }
        // SAFETY: as above; its status is set.
        if !unsafe { value.succeeded() } {
            self.fence();
        }
        false
    }
}
/// The check before a new stream's request on its idle lane: ENOTCONN once
/// the lane is fenced, zero otherwise. It is the fence's one load. The lane
/// has no queue pair to poll or ask: an idle lane whose link went down is
/// stopped by what the Agent says in its region, by its control's end or
/// by its session's failure.
///
/// # Safety
/// The context is live.
pub(crate) unsafe fn ready(context: *const Context) -> c_int {
    // SAFETY: the caller's live context, whose fence lives as long.
    if unsafe { (*(*context).fence).is_set() } {
        libc::ENOTCONN
    } else {
        0
    }
}
/// Waits for the route proof's completion `id` on `queue`, until `deadline`.
/// The caller's `check` runs before each CQ poll, which pauses 1 ms after a
/// poll that finds nothing: a server checks its exact authorization
/// generation and TLS channel. A failed check fences the lane, and a fenced
/// lane's wait ends with ENOTCONN.
///
/// # Safety
/// `r`'s context is the sole consumer of the idle proof QP, and its caller
/// retains every resource.
pub(crate) unsafe fn wait_proof_checked<B: Backend>(
    r: &Runtime<'_, B>,
    queue: *mut c_void,
    opcode: u32,
    id: u64,
    deadline: f64,
    mut check: impl FnMut() -> c_int,
) -> c_int {
    let mut values = [Completion::empty()];
    loop {
        if r.ended(deadline) {
            return if r.stopped() {
                libc::ECANCELED
            } else if r.fenced() {
                libc::ENOTCONN
            } else {
                libc::ETIMEDOUT
            };
        }
        let error = check();
        if error != 0 {
            r.fence();
            return error;
        }
        match r.poll(queue, &mut values, 1) {
            Err(()) => return libc::EIO,
            Ok(1) => {
                let length =
                    (opcode == ibv::IBV_WC_RECV).then_some(protocol::TLRangeFrameBytes as u32);
                // SAFETY: exact proof completion initialized fields; no receive frame is borrowed here.
                return if unsafe { r.valid(&values[0], opcode, false, length, Some(id)) } {
                    0
                } else {
                    libc::EPROTO
                };
            }
            _ => {}
        }
        // SAFETY: a plain sleep; no payload buffer is borrowed across it.
        unsafe { libc::usleep(1000) };
    }
}
const _: () = assert!(align_of::<Completion>() >= align_of::<ibv::ibv_wc>());
const _: () = assert!(size_of::<Completion>() == size_of::<ibv::ibv_wc>());

#[cfg(test)]
#[path = "verbs_tests.rs"]
mod tests;
