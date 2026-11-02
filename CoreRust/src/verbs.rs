//! Verbs posting and completion policy for client lanes and the share
//! server's uplink and route proof. Posts and polls go straight to the queue
//! pair's and completion queue's own provider calls (ibv.rs); polls fill
//! SDK-layout stack records directly: no allocation or conversion pass per
//! poll. A runtime's backend, chosen where it is made, decides only how a
//! post reaches its queue pair: a client lane's on the queue pair and key
//! read from its RDMA owner's view, returning the provider's result as it is
//! (`Runtime::new`); a share server lane's through its own queue::Queue,
//! which maps a failure to errno (`Runtime::direct`). Each backend is its own
//! instantiation: neither path tests which it is per post. Either way a post
//! loads the lane's fence (fence::Fence) once and is refused with ENOTCONN
//! once it is set. A failed poll, an error completion, a wait that sees the
//! lane's control end and, on a share server lane, a queue pair whose state
//! reads ERR set it. A wait loads the fence only at its liveness checks.
use crate::{fence::Fence, ibv, pace, protocol, queue, resources};
use std::{
    ffi::{c_int, c_void},
    mem::{MaybeUninit, offset_of},
    ops::Range,
    ptr,
    sync::{
        Mutex, PoisonError,
        atomic::{AtomicBool, Ordering},
    },
    time::Instant,
};
/// One lane's queue pair, slab and control as its posts and polls borrow
/// them. A client lane's `native` is its RDMA owner's view, or null without
/// one; a share server lane's is the queue::Queue it posts on. `send` and
/// `receive` are its completion queues. `fence` is the lane's, live as long
/// as the context: a client lane's worker's, a share server lane's queue's.
pub struct Context {
    pub(crate) native: *mut c_void,
    pub(crate) send: *mut c_void,
    pub(crate) receive: *mut c_void,
    pub(crate) slab: *mut u8,
    pub(crate) data: usize,
    pub(crate) slab_bytes: usize,
    pub(crate) slot: u32,
    pub(crate) depth: u32,
    pub(crate) stop: *const AtomicBool,
    pub(crate) control: *const crate::control::Control,
    pub(crate) fence: *const Fence,
    /// The lane's post log, live as long as the context, or null for a lane
    /// that keeps none (a share server lane's).
    pub(crate) posts: *const Posts,
}
/// How many of a lane's latest receive posts it remembers: two groups' worth
/// when a lane posts its receives one at a time.
const POSTS: usize = 2 * protocol::TLRangeDepth as usize + 2;
/// When a lane's latest receives were posted, by request and sequence. No
/// frame lands before its receive is posted, and a group's frames cross one
/// after another, so a wait can sleep through their bytes from the moment
/// its group's first receive was posted (pace.rs), before any of it landed.
/// The client lane's worker holds it: a successor's first group is posted
/// in one turn and waited for in the next, through another context.
#[derive(Default)]
pub(crate) struct Posts(Mutex<PostLog>);
#[derive(Default)]
struct PostLog {
    next: usize,
    posts: [Option<Post>; POSTS],
}
#[derive(Clone, Copy)]
struct Post {
    id: u64,
    first: u64,
    end: u64,
    at: Instant,
}
impl Posts {
    /// Records receives for `count` frames of request `id` from `sequence`,
    /// posted no earlier than `at`.
    fn record(&self, id: u64, sequence: u64, count: usize, at: Instant) {
        let mut log = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let slot = log.next % POSTS;
        log.posts[slot] = Some(Post {
            id,
            first: sequence,
            end: sequence.saturating_add(count as u64),
            at,
        });
        log.next = log.next.wrapping_add(1);
    }
    /// When the latest receive for frame `sequence` of request `id` was
    /// posted, while the log still holds it.
    fn posted(&self, id: u64, sequence: u64) -> Option<Instant> {
        let log = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        (1..=POSTS)
            .filter_map(|back| log.posts[log.next.wrapping_sub(back) % POSTS])
            .find(|post| post.id == id && (post.first..post.end).contains(&sequence))
            .map(|post| post.at)
    }
}
#[repr(C, align(8))]
struct Completion {
    bytes: [MaybeUninit<u8>; size_of::<ibv::ibv_wc>()],
}
impl Completion {
    fn empty() -> Self {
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
    unsafe fn id(&self) -> u64 {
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
const CHECK_POLLS: u32 = 1024;
const FRAME: usize = protocol::TLShareControlFrameBytes as usize;
/// What a CQ wait on an uplink path finds on the lane's control channel.
#[derive(Debug, PartialEq, Eq)]
enum Channel {
    Open,
    /// Bytes nobody asked for: no uplink transaction expects a TLS reply.
    Unsolicited,
    /// EOF or an error: the wait fails after one more poll finds nothing.
    Closed,
}
const MAX: usize = if protocol::TLShareDepth > protocol::TLRangeDepth {
    protocol::TLShareDepth as usize
} else {
    protocol::TLRangeDepth as usize
};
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
/// A client lane's queue pair and its memory region's key, which
/// registration fixed, read from its RDMA owner's view when the runtime is
/// made, and the lane's fence. The provider's result returns as it is.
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
/// A share server lane's own queue pair: `native` is its queue::Queue,
/// which carries the lane's fence.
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
    /// A client lane's runtime, on its RDMA owner's queue pair, or on none
    /// when its context names no view.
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
    /// A share server lane's runtime, on its own queue pair.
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
    fn stopped(&self) -> bool {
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
    /// The lane's control, checked from an uplink path's CQ wait. `inspect`
    /// reports EOF as pending too, so `open` decides first.
    fn live(&self) -> Channel {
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
    fn lost(&self) -> c_int {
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
    /// expired(), or the lane fenced: a wait's check every CHECK_POLLS empty
    /// polls, so a fenced lane's wait ends within that many polls while
    /// the polls in between load nothing more.
    fn ended(&self, deadline: f64) -> bool {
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
    fn slot(&self, index: usize) -> Option<*mut u8> {
        if self.c.slot == 0 {
            return None;
        }
        let offset = index.checked_mul(self.c.slot as usize)?;
        self.range(offset, self.c.slot as usize, self.c.data)
    }
    /// The client's control frames after the data: the uplink send frame
    /// (0), then the downlink receive R (1).
    fn control_frame(&self, index: usize) -> Option<*mut u8> {
        if self.c.data == 0 {
            return None;
        }
        self.range(self.c.data + index * FRAME, FRAME, self.c.slab_bytes)
    }
    /// Posts one work request: zero, the provider's refusal, or ENOTCONN,
    /// without posting, once the lane is fenced.
    pub(crate) fn post(&self, send: bool, bytes: *mut u8, length: u32, id: u64) -> c_int {
        // SAFETY: checked registered range remains live through DMA/completion or teardown.
        unsafe { self.backend.post(self.c.native, send, bytes, length, id) }
    }
    /// One poll of `queue`. A failed poll fences the lane.
    fn poll(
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
    unsafe fn valid(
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
    /// One control frame's completion. The wait also ends with the lane's
    /// control.
    fn wait_one(
        &self,
        queue: *mut c_void,
        opcode: u32,
        bit: bool,
        length: Option<u32>,
        id: u64,
    ) -> c_int {
        let deadline = self.now() + TIMEOUT;
        let mut empty = 0;
        let mut closing = false;
        let mut values = [Completion::empty()];
        loop {
            match self.poll(queue, &mut values, 1) {
                Err(()) => return libc::EIO,
                Ok(1) => {
                    // SAFETY: exactly one initialized completion, inspect only defined fields.
                    return if unsafe { self.valid(&values[0], opcode, bit, length, Some(id)) } {
                        0
                    } else {
                        libc::EIO
                    };
                }
                _ => {}
            }
            if closing {
                return self.lost();
            }
            empty += 1;
            if empty == CHECK_POLLS {
                empty = 0;
                if self.ended(deadline) {
                    return libc::EIO;
                }
                match self.live() {
                    Channel::Open => {}
                    Channel::Unsolicited => return libc::EPROTO,
                    Channel::Closed => closing = true,
                }
            }
        }
    }
}
/// Posts receives for frames `sequence..` of request `id` at `lengths`, into
/// `bank`'s slots from `slot`.
#[inline]
pub(crate) unsafe fn post_receives(
    context: *const Context,
    id: u64,
    sequence: u64,
    bank: u32,
    slot: u32,
    lengths: &[u32],
) -> c_int {
    // SAFETY: exclusive receive producer; caller owns native resources through return/DMA.
    let r = unsafe { Runtime::new(context) };
    if lengths.is_empty() {
        return 0;
    }
    if slot as usize + lengths.len() > r.c.depth as usize
        || slot as usize + lengths.len() > protocol::TLRangeDepth as usize
        || bank as u64 >= crate::cache::TLRemoteReaderCacheBankCount as u64
        || lengths
            .iter()
            .any(|&length| length == 0 || length > r.c.slot)
    {
        return libc::EINVAL;
    }
    let Some(first) = (bank as usize)
        .checked_mul(r.c.depth as usize)
        .and_then(|first| first.checked_add(slot as usize))
    else {
        return libc::EINVAL;
    };
    // Taken before the first post: no frame of these lands before it.
    // SAFETY: the context's log, or null, lives as long as the context.
    if let Some(posts) = unsafe { r.c.posts.as_ref() } {
        posts.record(id, sequence, lengths.len(), Instant::now());
    }
    for (index, &length) in lengths.iter().enumerate() {
        let Some(slot) = first.checked_add(index).and_then(|n| r.slot(n)) else {
            return libc::EINVAL;
        };
        let code = r.post(
            false,
            slot,
            length,
            id.wrapping_shl(32) ^ sequence.wrapping_add(index as u64),
        );
        if code != 0 {
            return code;
        }
    }
    0
}
/// The check before a new stream's first post on its idle lane: ENOTCONN
/// once the lane is fenced, zero otherwise. It is the fence's one load; the
/// first post repeats it. It neither polls nor reads the queue pair's
/// state, since on libthunderboltrdma neither can show an idle lane dead: a
/// poll of a queue with nothing posted returns before it reads a
/// descriptor, so it never returns the error the kernel marked, and the
/// state reads ERR only after a poll returned that error, which already
/// fenced the lane. An idle lane whose link went down is stopped by the
/// link watcher, by its control's end or by its session's failure alone.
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
/// Bounded completion ownership that may move with one pending lane transaction.
/// No CQ record or registered payload reference survives a progress call.
#[derive(Default)]
pub(crate) struct ReceiveProgress {
    pub(crate) seen: [bool; protocol::TLRangeDepth as usize],
    pub(crate) completed: usize,
    deadline: Option<f64>,
    /// When the latest poll of this group began: a frame of the group a
    /// later poll sees landed after it.
    polled: Option<Instant>,
    /// When the poll before the one that saw the latest frame land began:
    /// the frames after it, which land in order, start crossing later. A
    /// following group's frames are after it too.
    anchor: Option<Instant>,
    /// When the group's first receive was posted (`Posts`): the group's
    /// frames start crossing later.
    posted: Option<Instant>,
}
impl ReceiveProgress {
    /// The progress of the lane's next group, whose frames land after this
    /// group's: its waits count from this group's latest landing too. The
    /// latest poll stays behind: it took this group's receives alone, so the
    /// next group's frames may have landed before it began.
    pub(crate) fn following(&self) -> Self {
        Self {
            anchor: self.anchor,
            ..Self::default()
        }
    }
    /// Records a poll that began at `polled`, and whether it saw frames land.
    fn paced(&mut self, polled: Instant, landed: bool) {
        if landed && self.polled.is_some() {
            self.anchor = self.polled;
        }
        self.polled = Some(polled);
    }
    /// The earliest the first `until` frames can all have landed (pace.rs):
    /// all of them after the group's first receive was posted, and those
    /// after the last one seen after the poll before the one that saw it.
    /// Frames land in order, so once one at or past `until - 1` was seen,
    /// out of order, those before it have landed too.
    fn crossed(&self, lengths: &[u32], until: usize) -> Option<Instant> {
        let last = self.seen[..lengths.len()].iter().rposition(|&seen| seen);
        if last.is_some_and(|last| last + 1 >= until) {
            return None;
        }
        let after = last.map_or(0, |last| last + 1);
        let bytes =
            |range: Range<usize>| lengths[range].iter().map(|&length| u64::from(length)).sum();
        let polled = self
            .anchor
            .map(|anchor| pace::crossed(anchor, bytes(after..until)));
        let posted = self
            .posted
            .map(|posted| pace::crossed(posted, bytes(0..until)));
        polled.max(posted)
    }
    unsafe fn accept<B: Backend>(
        &mut self,
        r: &Runtime<'_, B>,
        values: &[Completion],
        id: u64,
        sequence: u64,
        lengths: &[u32],
    ) -> Result<(), ()> {
        if values.len() > lengths.len() - self.completed {
            return Err(());
        }
        for value in values {
            // SAFETY: status is initialized even on failure. No other WC field,
            // registered header or payload is read before success is established.
            if !unsafe { r.valid(value, ibv::IBV_WC_RECV, true, None, None) } {
                return Err(());
            }
            // SAFETY: successful receive initializes wr_id and byte_len. Match
            // exact reservations, including out-of-order partial CQ progress.
            let actual = unsafe { value.id() };
            let Some(index) = (0..lengths.len())
                .find(|&index| actual == id.wrapping_shl(32) ^ sequence.wrapping_add(index as u64))
            else {
                return Err(());
            };
            if self.seen[index]
                // SAFETY: successful receive defines byte_len; expected size
                // comes from the admitted request, never untrusted frame bytes.
                || unsafe { value.field(offset_of!(ibv::ibv_wc, byte_len)) } != lengths[index]
            {
                return Err(());
            }
            self.seen[index] = true;
            self.completed += 1;
        }
        Ok(())
    }
}

/// With wait=false this makes at most ONE native CQ poll, even after an empty
/// or partial result. The caller retains progress until the group fully retires.
/// A waiting poll returns once the group's first `until` (1..=lengths.len())
/// receives retired: a caller can act as each frame of a group lands. A poll
/// takes at most the group's receives still outstanding: the lane may have
/// later receives posted, whose frames land after the group's. With `slack`
/// the lane has receives posted behind the awaited frames, so seeing them
/// late idles no link: the wait dozes (pace.rs) instead of napping.
/// It also ends with the lane's control: its EOF fails the wait as transport
/// loss once one more poll leaves those receives incomplete, and unread
/// control bytes fail it as a protocol error. A fenced lane's wait fails at
/// its next liveness check.
#[allow(clippy::too_many_arguments)]
pub(crate) unsafe fn poll_receive_progress(
    context: *const Context,
    id: u64,
    sequence: u64,
    lengths: &[u32],
    progress: &mut ReceiveProgress,
    wait: bool,
    until: usize,
    slack: bool,
) -> c_int {
    // SAFETY: same sole-CQ-owner/retained-resource contract as blocking polling.
    let r = unsafe { Runtime::new(context) };
    if lengths.len() > protocol::TLRangeDepth as usize
        || progress.completed > lengths.len()
        || lengths
            .iter()
            .any(|&length| length == 0 || length > r.c.slot)
        || progress.seen[..lengths.len()]
            .iter()
            .filter(|&&seen| seen)
            .count()
            != progress.completed
        || progress.seen[lengths.len()..].iter().any(|&seen| seen)
        || !(1..=lengths.len()).contains(&until)
    {
        return libc::EINVAL;
    }
    let landed = |progress: &ReceiveProgress| progress.seen[..until].iter().all(|&seen| seen);
    if progress.completed == lengths.len() || (wait && landed(progress)) {
        return 0;
    }
    if !wait {
        // Early progress runs on an owner that must not wait: it never
        // starts the receive timeout of a successor that is not its own.
        if r.stopped() {
            return libc::EIO;
        }
    } else if let Some(deadline) = progress.deadline {
        if r.expired(deadline) {
            return libc::EIO;
        }
    } else {
        // The CQ budget begins with the first waiting poll, while the early
        // seen mask and count remain unchanged.
        progress.deadline = Some(r.now() + TIMEOUT);
        // SAFETY: as in post_receives.
        progress.posted =
            unsafe { r.c.posts.as_ref() }.and_then(|posts| posts.posted(id, sequence));
    }
    let mut empty = 0;
    let mut closing = false;
    let mut values: [Completion; MAX] = std::array::from_fn(|_| Completion::empty());
    loop {
        let polled = Instant::now();
        let outstanding = lengths.len() - progress.completed;
        let Ok(found) = r.poll(r.c.receive, &mut values, outstanding) else {
            return libc::EIO;
        };
        // SAFETY: the native poll initialized precisely these returned WC records.
        if unsafe { progress.accept(&r, &values[..found], id, sequence, lengths) }.is_err() {
            return libc::EIO;
        }
        progress.paced(polled, found > 0);
        if !wait || landed(progress) {
            return 0;
        }
        if closing {
            return r.lost();
        }
        if found == 0 {
            empty += 1;
            if empty >= CHECK_POLLS {
                empty = 0;
                if r.ended(progress.deadline.expect("initialized receive deadline")) {
                    return libc::EIO;
                }
                match r.live() {
                    Channel::Open => {}
                    Channel::Unsolicited => return libc::EPROTO,
                    // The frames of a refusal that ends the lane land before
                    // its EOF: poll once more before giving up.
                    Channel::Closed => closing = true,
                }
            }
            // Nothing can land before the awaited frames' bytes crossed.
            if !closing && let Some(crossed) = progress.crossed(lengths, until) {
                if !slack {
                    pace::nap(crossed);
                } else if pace::doze(crossed) {
                    // A doze lasts many polls: the checks still run about
                    // every 16 dozes.
                    empty += CHECK_POLLS / 16;
                }
            }
        } else {
            empty = 0;
        }
    }
}
/// Sends the first `length` bytes of write send slot `slot`: one write
/// message, its header and payload, at exactly the length the server posted
/// its receive.
pub(crate) unsafe fn post_send(
    context: *const Context,
    slot: u32,
    id: u64,
    sequence: u64,
    length: u32,
) -> c_int {
    // SAFETY: idle send slot initialized by the transfer engine, kept registered through completion.
    let r = unsafe { Runtime::new(context) };
    if slot as u64 >= protocol::TLShareWriteSendSlots as u64 || length == 0 || length > r.c.slot {
        return libc::EINVAL;
    }
    let Some(bytes) = r.slot(slot as usize) else {
        return libc::EINVAL;
    };
    r.post(true, bytes, length, id.wrapping_shl(32) ^ sequence)
}
/// Waits for at least one of `limit` in-flight write data SENDs. The wait
/// also ends with the lane's control: a closed control fails it as transport
/// loss once one more poll finds nothing, and unread control bytes fail it.
pub(crate) unsafe fn poll_send(context: *const Context, limit: u32) -> c_int {
    // SAFETY: sole send CQ consumer with retained resources.
    let r = unsafe { Runtime::new(context) };
    if limit == 0 || limit as u64 > protocol::TLShareDepth as u64 {
        return -1;
    }
    let deadline = r.now() + TIMEOUT;
    let mut empty = 0;
    let mut closing = false;
    let mut values: [Completion; MAX] = std::array::from_fn(|_| Completion::empty());
    loop {
        let Ok(found) = r.poll(r.c.send, &mut values, limit as usize) else {
            return -1;
        };
        for value in &values[..found] {
            // SAFETY: initialized completion; SEND defines status/opcode, no receive-only fields read.
            if !unsafe { r.valid(value, ibv::IBV_WC_SEND, false, None, None) } {
                return -1;
            }
        }
        if found > 0 {
            return found as c_int;
        }
        if closing {
            r.lost();
            return -1;
        }
        empty += 1;
        if empty == CHECK_POLLS {
            empty = 0;
            if r.ended(deadline) {
                return -1;
            }
            match r.live() {
                Channel::Open => {}
                Channel::Unsolicited => return -1,
                Channel::Closed => closing = true,
            }
        }
    }
}
/// Sends one sealed uplink frame from the lane's uplink send frame and waits
/// for its completion, which also ends with the lane's control.
#[inline]
pub(crate) unsafe fn send_uplink(context: *const Context, frame: &[u8; FRAME]) -> c_int {
    // SAFETY: exclusive idle uplink send frame, retained context.
    let r = unsafe { Runtime::new(context) };
    let Some(slot) = r.control_frame(0) else {
        return libc::EINVAL;
    };
    // SAFETY: the stack frame is disjoint from the registered send frame, which
    // no SEND uses: the previous uplink SEND completed before its call returned.
    unsafe { ptr::copy_nonoverlapping(frame.as_ptr(), slot, FRAME) };
    let code = r.post(
        true,
        slot,
        FRAME as u32,
        protocol::TLShareUplinkWorkID as u64,
    );
    if code != 0 {
        return code;
    }
    r.wait_one(
        r.c.send,
        ibv::IBV_WC_SEND,
        false,
        None,
        protocol::TLShareUplinkWorkID as u64,
    )
}
/// Posts the downlink receive R for a write's next acknowledgement or final
/// frame. The client posts it before anything the server answers.
pub(crate) unsafe fn post_downlink(context: *const Context) -> c_int {
    // SAFETY: R is idle: its previous receive completed before poll_downlink
    // returned. The caller retains registration through completion/retirement.
    let r = unsafe { Runtime::new(context) };
    let Some(slot) = r.control_frame(1) else {
        return libc::EINVAL;
    };
    // SAFETY: checked exclusive initialized allocation before posting receive DMA.
    unsafe { ptr::write_bytes(slot, 0, FRAME) };
    r.post(
        false,
        slot,
        FRAME as u32,
        protocol::TLShareDownlinkWorkID as u64,
    )
}
/// Waits for R's exact-length completion, then copies the frame out. The
/// wait also ends with the lane's control.
pub(crate) unsafe fn poll_downlink(context: *const Context, frame: &mut [u8; FRAME]) -> c_int {
    // SAFETY: sole CQ consumer and disjoint output; R is read only after its
    // validated completion.
    let r = unsafe { Runtime::new(context) };
    let Some(slot) = r.control_frame(1) else {
        return libc::EINVAL;
    };
    let code = r.wait_one(
        r.c.receive,
        ibv::IBV_WC_RECV,
        true,
        Some(FRAME as u32),
        protocol::TLShareDownlinkWorkID as u64,
    );
    if code == 0 {
        // SAFETY: successful receive proves initialized bytes and DMA completion for this slot.
        unsafe { ptr::copy_nonoverlapping(slot, frame.as_mut_ptr(), FRAME) };
    }
    code
}
/// One poll of the receive CQ (or the send CQ, when `send`) for a control
/// frame: Ok(false) when empty, Ok(true) for one successful RECV of exactly
/// `length` bytes (or SEND) with work ID `id`, and EPROTO for any other
/// completion. The caller owns that CQ.
pub(crate) unsafe fn take_frame(
    context: *const Context,
    send: bool,
    id: u64,
    length: u32,
) -> Result<bool, c_int> {
    // SAFETY: a share server lane's context, sole consumer of this CQ with
    // retained resources.
    let r = unsafe { Runtime::direct(context) };
    let mut values = [Completion::empty()];
    let (queue, opcode, bit, length) = if send {
        (r.c.send, ibv::IBV_WC_SEND, false, None)
    } else {
        (r.c.receive, ibv::IBV_WC_RECV, true, Some(length))
    };
    match r.poll(queue, &mut values, 1) {
        Err(()) => Err(libc::EIO),
        Ok(0) => Ok(false),
        // SAFETY: exactly one initialized completion; inspect only defined fields.
        Ok(_) if unsafe { r.valid(&values[0], opcode, bit, length, Some(id)) } => Ok(true),
        Ok(_) => Err(libc::EPROTO),
    }
}
pub(crate) unsafe fn wait_proof(
    context: *const Context,
    queue: *mut c_void,
    opcode: u32,
    id: u64,
    deadline: f64,
) -> c_int {
    // SAFETY: sole consumer of the new proof QP, retained native resources/control channel.
    let r = unsafe { Runtime::new(context) };
    // SAFETY: identical sole-consumer resource contract; this closure only inspects
    // the retained fixed client control and never borrows registered payloads.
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
/// The server checks its exact authorization generation and TLS channel before
/// each CQ poll, which pauses 1 ms after a poll that finds nothing. A failed
/// check fences the lane, and a fenced lane's wait ends with ENOTCONN.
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
