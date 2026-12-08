//! Made-up verbs objects for the library's tests: a context whose ops are a
//! test's own functions, with a queue pair, a memory region and two
//! completion queues on it, linked as librdma links the ones it hands out.
//! Production code posts and polls them through the SDK's inline dispatch
//! (ibv.rs), so a test sees each unchained work request and each poll. A
//! device made with `calls` routes them to functions shaped like a verbs
//! callback table's post and poll instead, so a model written against that
//! shape needs no change.
//!
//! `Wire::pair` makes two devices whose queue pairs are connected through a
//! model of the Thunderbolt device (`Wire`), for a test that runs both ends
//! of a connection: what one end sends lands in the receives the other
//! posted.
use super::*;
use crate::{queue, resources};
use std::{
    collections::VecDeque,
    mem, ptr, slice,
    sync::{
        Arc, Mutex, MutexGuard, PoisonError,
        atomic::{AtomicU32, Ordering},
    },
};

/// The extents registered behind made-up devices' slabs (`extent`): where
/// each is, its length and its memory region, whose key a post in it must
/// name.
struct Extent(usize, usize, *mut ibv_mr);
// SAFETY: the region is a leaked allocation that `forget` alone frees.
unsafe impl Send for Extent {}
static EXTENTS: Mutex<Vec<Extent>> = Mutex::new(Vec::new());
static KEYS: AtomicU32 = AtomicU32::new(0x4000_0000);

/// Registers `length` bytes at `bytes` as an extent, as librdma would: a
/// memory region with a key no other has.
pub(crate) fn extent(bytes: *mut u8, length: usize) -> *mut ibv_mr {
    // SAFETY: an all-integer and pointer record, for which zero is valid.
    let mut region: Box<ibv_mr> = Box::new(unsafe { mem::zeroed() });
    region.lkey = KEYS.fetch_add(1, Ordering::Relaxed);
    let region = Box::into_raw(region);
    EXTENTS
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .push(Extent(bytes as usize, length, region));
    region
}
/// Deregisters `region` if it is an extent's: any other is a device's own.
pub(crate) fn forget(region: *mut ibv_mr) {
    let mut extents = EXTENTS.lock().unwrap_or_else(PoisonError::into_inner);
    if let Some(at) = extents.iter().position(|extent| extent.2 == region) {
        // SAFETY: the allocation `extent` leaked, freed once.
        drop(unsafe { Box::from_raw(extents.swap_remove(at).2) });
    }
}
/// The key a post at `bytes` on `device` must name: its extent's, or the
/// device's slab's.
fn key(device: &Device, bytes: *mut u8) -> u32 {
    let at = bytes as usize;
    EXTENTS
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .iter()
        .find(|extent| (extent.0..extent.0 + extent.1).contains(&at))
        // SAFETY: an extent's live region.
        .map_or(device.mr.lkey, |extent| unsafe { (*extent.2).lkey })
}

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
    /// The objects an owner's retirement destroyed (`destroy`), a bit each.
    destroyed: AtomicU32,
    /// The wire a device of a pair is an end of, which it keeps alive, and
    /// which end; null for any other device.
    wire: *const Wire,
    end: usize,
}
/// A device's queue pair and its completion queues, as `Device::destroy`
/// and `Device::destroyed` name them.
pub(crate) const QUEUE_PAIR: u32 = 1;
pub(crate) const SEND_QUEUE: u32 = 2;
pub(crate) const RECEIVE_QUEUE: u32 = 4;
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
        // records, an unset fence and no destroyed object, for each of
        // which zero is valid.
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
    /// Hands one work request to the device's model: its wire, or its
    /// `calls`.
    ///
    /// # Safety
    /// What the model's post needs of the request.
    unsafe fn post(&self, send: bool, bytes: *mut u8, length: u32, id: u64) -> c_int {
        // SAFETY: the count `Wire::pair` gave this device keeps its wire
        // live; the request is the caller's.
        unsafe {
            match self.wire.as_ref() {
                Some(wire) => wire.post(self.end, send, bytes, length, id),
                None => (self.calls.unwrap().post)(self.native, send, bytes, length, id),
            }
        }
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
    /// The device's objects as creation hands a queue pair's out
    /// (resources::create): an owner of them and of a new zeroed slab of
    /// `slab_bytes`, all of it data, and the owner's view. Retiring the
    /// owner destroys the objects (`destroy`), through the destructors the
    /// library's test binary defines (endpoint_tests.rs), and frees the
    /// slab. The device itself stays its test's, which keeps it until the
    /// owner has retired.
    pub(crate) fn created(&mut self, slab_bytes: usize) -> resources::Created {
        // The slab is shared memory with room for a link's extents behind
        // it, as a link's is (endpoint.rs): zeros, whose pages are never
        // touched unless a message uses them.
        let reserve = slab_bytes + resources::EXTENTS * crate::links::EXTENT;
        let shared = crate::slab::Slab::create(reserve).expect("a slab of shared memory");
        let view = self.view(shared.base().cast(), slab_bytes, slab_bytes);
        // SAFETY: the device's objects, which its test lends to this owner
        // alone, and the slab above; the made-up destructors take each,
        // and nothing borrows them yet.
        let owner = Box::new(unsafe { resources::Owner::with(view, Some(shared)) });
        resources::Created {
            owner: Box::into_raw(owner),
            view,
            ..resources::Created::default()
        }
    }
    /// Destroys `object` of the device, as librdma's destructor would: the
    /// queue pair before either completion queue, and each once. A queue
    /// pair that goes takes what it posted off its wire, so nothing lands
    /// in its slab again. Always zero.
    pub(crate) fn destroy(&self, object: u32) -> c_int {
        let before = self.destroyed.fetch_or(object, Ordering::SeqCst);
        assert_eq!(before & object, 0, "an object is destroyed once");
        if object == QUEUE_PAIR {
            // SAFETY: the count `Wire::pair` gave this device keeps its
            // wire live.
            if let Some(wire) = unsafe { self.wire.as_ref() } {
                wire.detach(self.end);
            }
        } else {
            assert_ne!(before & QUEUE_PAIR, 0, "the queue pair goes first");
        }
        0
    }
    /// The objects `destroy` took, a bit each.
    pub(crate) fn destroyed(&self) -> u32 {
        self.destroyed.load(Ordering::SeqCst)
    }
}
impl Drop for Device {
    fn drop(&mut self) {
        if !self.wire.is_null() {
            // SAFETY: the count `Wire::pair` gave this device.
            let wire = unsafe { Arc::from_raw(self.wire) };
            wire.detach(self.end);
        }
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
    assert_eq!(
        key,
        self::key(device, bytes),
        "the key of the slab or its extent"
    );
    // SAFETY: the model's post, given what the request names.
    let result = unsafe { device.post(true, bytes, length, id) };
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
    assert_eq!(
        key,
        self::key(device, bytes),
        "the key of the slab or its extent"
    );
    // SAFETY: the model's post, given what the request names.
    let result = unsafe { device.post(false, bytes, length, id) };
    if result != 0 {
        // SAFETY: the caller's bad-request output.
        unsafe { *bad = wr };
    }
    result
}
unsafe extern "C" fn call_poll(cq: *mut ibv_cq, limit: c_int, records: *mut ibv_wc) -> c_int {
    // SAFETY: a device's completion queue.
    let own = unsafe { (*cq).cq_context };
    // SAFETY: as above.
    let device = unsafe { Device::of(own) };
    let send = ptr::eq(cq, &device.send);
    // SAFETY: the count `Wire::pair` gave this device keeps its wire live.
    let Some(wire) = (unsafe { device.wire.as_ref() }) else {
        let queue = if send {
            device.send_tag
        } else {
            device.receive_tag
        };
        // SAFETY: the model's poll, given the caller's output.
        return unsafe { (device.calls.unwrap().poll)(queue, limit, records.cast()) };
    };
    // SAFETY: the caller's output.
    let (found, failed) = unsafe { wire.poll(device.end, send, limit, records) };
    if failed {
        // SAFETY: the device's own queue pair, whose state only the thread
        // that polls it reads, as with the provider's; nothing borrowed
        // from the device is used again.
        unsafe { (&raw mut (*own.cast::<Device>()).qp.state).write(IBV_QPS_ERR) };
    }
    found
}

/// What becomes of one SEND on a wire, as its tap decides when it is posted.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Fate {
    /// It lands in the peer's oldest receive.
    Deliver,
    /// It is lost on the way, as an unreliable connection loses a message:
    /// it completes in its turn and takes no receive.
    Lose,
    /// It waits, and every later SEND of its end behind it, until
    /// `Wire::release`; then it lands.
    Hold,
}
struct Receive {
    at: usize,
    length: u32,
    id: u64,
}
struct Message {
    at: usize,
    /// The sender's bytes when it posted the SEND, and what lands instead
    /// when the tap changed them.
    posted: Vec<u8>,
    landing: Option<Vec<u8>>,
    id: u64,
    fate: Fate,
}
/// One completion as a poll writes it: (status, opcode, work ID, length).
type Record = (u32, u32, u64, u32);
/// One queue pair: its posted receives and undelivered SENDs, oldest first,
/// the completions its two queues hold, and whether a message of the wrong
/// length ended it.
#[derive(Default)]
struct End {
    receives: VecDeque<Receive>,
    sends: VecDeque<Message>,
    sent: VecDeque<Record>,
    received: VecDeque<Record>,
    errored: bool,
}
type Tap = Box<dyn FnMut(usize, &mut Vec<u8>) -> Fate + Send>;
struct Model {
    ends: [End; 2],
    tap: Option<Tap>,
    entries: usize,
}
impl Model {
    /// Queues one completion at `end`. A completion queue that would hold
    /// more than its entries fails the test: the device would have lost it.
    fn complete(&mut self, end: usize, send: bool, record: Record) {
        let entries = self.entries;
        let (queue, name) = match send {
            true => (&mut self.ends[end].sent, "send"),
            false => (&mut self.ends[end].received, "receive"),
        };
        assert!(
            queue.len() < entries,
            "end {end}'s {name} completion queue holds at most {entries} completions"
        );
        queue.push_back(record);
    }
    /// Moves every SEND that can move, each end's in the order it was
    /// posted: one that is not held, once the peer's oldest receive exists.
    ///
    /// # Safety
    /// Every posted request's memory is live, as `Wire::post` requires.
    unsafe fn settle(&mut self) {
        for from in 0..2 {
            let to = 1 - from;
            // An end whose queue pair errored sends nothing more.
            while !self.ends[from].errored
                && !self.ends[to].receives.is_empty()
                && let Some(message) = self.ends[from]
                    .sends
                    .pop_front_if(|message| message.fate != Fate::Hold)
            {
                assert!(
                    // SAFETY: the SEND's live range.
                    unsafe { lent(message.at, message.posted.len()) } == message.posted,
                    "end {from} changed the bytes of SEND {:#x} before it completed",
                    message.id
                );
                if message.fate == Fate::Deliver {
                    let receive = self.ends[to].receives.pop_front().unwrap();
                    let bytes = message.landing.as_ref().unwrap_or(&message.posted);
                    if bytes.len() == receive.length as usize {
                        // SAFETY: the receive's live range, of this length.
                        unsafe {
                            ptr::copy_nonoverlapping(
                                bytes.as_ptr(),
                                ptr::with_exposed_provenance_mut(receive.at),
                                bytes.len(),
                            )
                        };
                        let record = (IBV_WC_SUCCESS, IBV_WC_RECV, receive.id, receive.length);
                        self.complete(to, false, record);
                    } else {
                        // A message of another length fails its receive and
                        // the queue pair with it, which flushes the rest.
                        self.ends[to].errored = true;
                        let record = (IBV_WC_LOC_LEN_ERR, IBV_WC_RECV, receive.id, receive.length);
                        self.complete(to, false, record);
                        while let Some(other) = self.ends[to].receives.pop_front() {
                            let record = (IBV_WC_WR_FLUSH_ERR, IBV_WC_RECV, other.id, other.length);
                            self.complete(to, false, record);
                        }
                    }
                }
                self.complete(from, true, (IBV_WC_SUCCESS, IBV_WC_SEND, message.id, 0));
            }
        }
    }
}
/// The `length` bytes a request lends at `at`.
///
/// # Safety
/// The request's range is live and initialized.
unsafe fn lent<'a>(at: usize, length: usize) -> &'a [u8] {
    // SAFETY: the caller's range.
    unsafe { slice::from_raw_parts(ptr::with_exposed_provenance(at), length) }
}

/// Two connected queue pairs, as the Thunderbolt device connects them. End 0
/// and end 1 are the devices `pair` returns, in that order.
///
/// - A SEND waits, behind the SENDs its end posted before it, until the
///   peer's oldest posted receive exists, and completes only then.
/// - A message of the receive's own length is copied into it, and both
///   complete with success.
/// - A message of any other length completes the receive with
///   IBV_WC_LOC_LEN_ERR and ends the receiving queue pair: its other posted
///   receives complete with IBV_WC_WR_FLUSH_ERR, its undelivered SENDs never
///   move, each later post on it is taken and completes at once with
///   IBV_WC_WR_FLUSH_ERR, and its state reads IBV_QPS_ERR once a poll
///   returns one of those completions, as the provider's poll leaves it.
///   No post is refused: the provider's posts never read the queue pair's
///   state, and verbs flushes a request posted in the error state. So
///   whatever its owner does first after the error, a post or a poll, the
///   next poll shows it a completion in error. The SEND still completes
///   with success. Later SENDs toward that end wait: no receive exists for
///   them.
/// - A lost SEND (`tap`) completes in its turn and takes no receive.
///
/// The model keeps the bytes each SEND had when it was posted, and fails the
/// test if its sender changed them before it completed, or if a completion
/// queue would hold more than its entries. A failure found inside a post is
/// a panic in a provider call, which ends the test process.
///
/// One lock serializes the model, and no call into it waits, so a test
/// drives both ends from one thread or each from its own. An end's posted
/// memory stays live until its device is gone; a device that drops takes
/// what it posted off the wire.
pub(crate) struct Wire(Mutex<Model>);
impl Wire {
    /// A wire and its two devices, in the RTS state, each with a memory
    /// region of key `lkey` and completion queues of `entries` entries.
    pub(crate) fn pair(lkey: u32, entries: usize) -> (Arc<Self>, [Box<Device>; 2]) {
        let wire = Arc::new(Self(Mutex::new(Model {
            ends: Default::default(),
            tap: None,
            entries,
        })));
        let devices = [0, 1].map(|end| {
            let mut device = Device::new(call_send, call_receive, call_poll, lkey);
            device.wire = Arc::into_raw(Arc::clone(&wire));
            device.end = end;
            device.qp.state = IBV_QPS_RTS;
            device.send.cqe = entries as c_int;
            device.receive.cqe = entries as c_int;
            device
        });
        (wire, devices)
    }
    fn model(&self) -> MutexGuard<'_, Model> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }
    /// Decides each SEND posted from now on, in place of any earlier tap:
    /// `tap(end, bytes)` sees the end that posts it and a copy of its
    /// bytes, which it may change, their length too, and what it leaves
    /// is what lands. Without a tap every SEND is delivered as it is. The
    /// tap runs inside the model, so it calls nothing of the wire or its
    /// devices.
    pub(crate) fn tap(&self, tap: impl FnMut(usize, &mut Vec<u8>) -> Fate + Send + 'static) {
        self.model().tap = Some(Box::new(tap));
    }
    /// Lets every held SEND go: each lands in its turn.
    pub(crate) fn release(&self) {
        let mut model = self.model();
        for end in &mut model.ends {
            for message in &mut end.sends {
                message.fate = Fate::Deliver;
            }
        }
        // SAFETY: what post()'s callers keep live.
        unsafe { model.settle() };
    }
    /// What `end` has posted that the wire still holds: its SENDs that have
    /// not completed, and its receives that nothing landed in.
    pub(crate) fn posted(&self, end: usize) -> (usize, usize) {
        let model = self.model();
        (model.ends[end].sends.len(), model.ends[end].receives.len())
    }
    /// One work request at `end`: zero. Once its queue pair errored, the
    /// request goes nowhere and completes with IBV_WC_WR_FLUSH_ERR.
    ///
    /// # Safety
    /// `bytes` is live for `length` bytes until the request completes or
    /// the end's device is gone: initialized and unchanged for a SEND,
    /// writable and unread for a receive.
    unsafe fn post(&self, end: usize, send: bool, bytes: *mut u8, length: u32, id: u64) -> c_int {
        let mut model = self.model();
        if model.ends[end].errored {
            let opcode = if send { IBV_WC_SEND } else { IBV_WC_RECV };
            let length = if send { 0 } else { length };
            model.complete(end, send, (IBV_WC_WR_FLUSH_ERR, opcode, id, length));
            return 0;
        }
        let at = bytes.expose_provenance();
        if send {
            // SAFETY: the SEND's range.
            let posted = unsafe { lent(at, length as usize) }.to_vec();
            let (mut fate, mut landing) = (Fate::Deliver, None);
            if let Some(tap) = model.tap.as_mut() {
                let mut bytes = posted.clone();
                fate = tap(end, &mut bytes);
                landing = (bytes != posted).then_some(bytes);
            }
            model.ends[end].sends.push_back(Message {
                at,
                posted,
                landing,
                id,
                fate,
            });
        } else {
            model.ends[end]
                .receives
                .push_back(Receive { at, length, id });
        }
        // SAFETY: what this and every earlier caller keeps live.
        unsafe { model.settle() };
        0
    }
    /// One poll of `end`'s send or receive completion queue: how many of at
    /// most `limit` records it wrote, oldest first, and whether any of them
    /// is a failed completion.
    ///
    /// # Safety
    /// `records` is writable for `limit` records.
    unsafe fn poll(
        &self,
        end: usize,
        send: bool,
        limit: c_int,
        records: *mut ibv_wc,
    ) -> (c_int, bool) {
        let mut model = self.model();
        let end = &mut model.ends[end];
        let queue = if send {
            &mut end.sent
        } else {
            &mut end.received
        };
        let found = queue.len().min(usize::try_from(limit).unwrap_or(0));
        let mut failed = false;
        for (index, (status, opcode, id, length)) in queue.drain(..found).enumerate() {
            failed |= status != IBV_WC_SUCCESS;
            // SAFETY: one of the caller's `limit` records.
            unsafe { complete(records, index, status, opcode, id, length) };
        }
        (found as c_int, failed)
    }
    /// Takes what `end` posted off the wire: its device is gone, and
    /// nothing reads or writes its memory again.
    fn detach(&self, end: usize) {
        let mut model = self.model();
        model.ends[end].receives.clear();
        model.ends[end].sends.clear();
    }
}
