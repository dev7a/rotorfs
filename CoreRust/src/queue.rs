//! One queue pair's posts and completion polls on the share server's side:
//! a lane's read SENDs, write ring receives and uplink frames, and a peer
//! proof's or route probe's frames. Each post is one unchained work request
//! through the SDK's inline dispatch (ibv.rs), built by send() or receive(),
//! which a client lane's posts use too, and each poll one call of the
//! completion queue's own poll; nothing here allocates, locks or makes a
//! system call per message. Completion records live uninitialized on the
//! caller's stack, and a failed completion's status is the only member read.
//! Every post first loads its lane's fence (fence.rs) and posts nothing once
//! it is set.
use crate::{fence::Fence, ibv, protocol, resources};
use errno::{Errno, errno, set_errno};
use std::{
    ffi::{CStr, c_int},
    fmt,
    io::{self, Write},
    mem::MaybeUninit,
    ptr,
    sync::atomic::{AtomicI32, Ordering},
};

/// Whether `qp`'s state reads ERR, as the provider's poll leaves it once it
/// returns the error the kernel marked in a descriptor ring. The provider
/// writes the state only on the thread that polls or modifies the queue
/// pair, so only that thread, or one ordered after it, reads it.
///
/// # Safety
/// `qp` is a live queue pair, and no other thread polls or modifies it
/// during the read.
#[inline]
pub(crate) unsafe fn errored(qp: *const ibv::ibv_qp) -> bool {
    // SAFETY: the caller's live queue pair; a plain read of the public word.
    unsafe { (*qp).state == ibv::IBV_QPS_ERR }
}
/// A fenced post's refusal: ENOTCONN, also left in errno.
#[cold]
#[inline(never)]
fn refused() -> c_int {
    set_errno(Errno(libc::ENOTCONN));
    libc::ENOTCONN
}

/// How long a completion wait takes before it fails, in seconds, and how
/// many polls that find nothing pass between its liveness and deadline
/// checks.
pub(crate) const COMPLETION_TIMEOUT: f64 = 10.;
pub(crate) const CHECK_POLLS: u32 = 1024;
/// The completions a peer proof's wait takes per poll.
const PROOF_POLL: usize = 16;
const DEPTH: usize = protocol::TLShareDepth as usize;

/// errno, or `missing` when it is zero.
pub(crate) fn errno_or(missing: c_int) -> c_int {
    match errno().0 {
        0 => missing,
        error => error,
    }
}
/// Writes one line to stderr in one write, cut at 255 bytes. Only failures
/// report, so this stays out of the posts and polls it serves.
#[cold]
#[inline(never)]
fn report(line: fmt::Arguments<'_>) {
    let mut bytes = [0; 256];
    let mut cursor = io::Cursor::new(&mut bytes[..255]);
    let _ = cursor.write_fmt(line);
    let length = cursor.position() as usize;
    bytes[length] = b'\n';
    let _ = io::stderr().write_all(&bytes[..=length]);
}
/// librdma's name for a completion status.
fn status_name(status: u32) -> &'static str {
    // SAFETY: librdma returns a static string for any status, or null.
    let name = unsafe { ibv::ibv_wc_status_str(status) };
    if name.is_null() {
        return "(null)";
    }
    // SAFETY: a static, terminated string.
    unsafe { CStr::from_ptr(name) }.to_str().unwrap_or("?")
}

/// The raw monotonic clock, which every completion deadline uses.
pub(crate) use crate::control::monotonic;

/// When a lane or a peer proof stops: once its own flag or the process's is
/// nonzero. Either may be null for none. The native owner keeps both live
/// while the lane or proof runs.
#[derive(Clone, Copy)]
pub(crate) struct Stop {
    pub(crate) own: *const AtomicI32,
    pub(crate) process: *const AtomicI32,
}
impl Stop {
    #[cfg(test)]
    pub(crate) const NONE: Self = Self {
        own: ptr::null(),
        process: ptr::null(),
    };
    #[inline]
    pub(crate) fn requested(&self) -> bool {
        let set = |flag: *const AtomicI32| {
            // SAFETY: null or atomic storage the native owner keeps live.
            unsafe { flag.as_ref() }.is_some_and(|flag| flag.load(Ordering::SeqCst) != 0)
        };
        set(self.own) || set(self.process)
    }
}

/// One unchained, signaled SEND of `length` bytes at `bytes`, under the
/// memory region key `lkey`, with work ID `id`, posted on `qp`: librdma's
/// result, as it is, or ENOTCONN, without posting, once `fence` is set.
///
/// # Safety
/// The queue pair is live, and the range lies in the registered slab and
/// stays untouched until the SEND completes or the queue pair is gone.
#[inline]
pub(crate) unsafe fn send(
    qp: *mut ibv::ibv_qp,
    lkey: u32,
    fence: &Fence,
    bytes: *const u8,
    length: u32,
    id: u64,
) -> c_int {
    if fence.is_set() {
        return refused();
    }
    let mut entry = ibv::ibv_sge {
        addr: bytes.expose_provenance() as u64,
        length,
        lkey,
    };
    let mut request = ibv::ibv_send_wr {
        wr_id: id,
        sg_list: &mut entry,
        num_sge: 1,
        opcode: ibv::IBV_WR_SEND,
        send_flags: ibv::IBV_SEND_SIGNALED,
        ..ibv::ibv_send_wr::ZERO
    };
    let mut bad = ptr::null_mut();
    // SAFETY: the caller's live queue pair and registered range; the request
    // lives through the call.
    unsafe { ibv::post_send(qp, &mut request, &mut bad) }
}
/// One unchained receive of `length` bytes into `bytes`, as send() posts a
/// SEND.
///
/// # Safety
/// As for send(); nothing reads the range until its completion.
#[inline]
pub(crate) unsafe fn receive(
    qp: *mut ibv::ibv_qp,
    lkey: u32,
    fence: &Fence,
    bytes: *mut u8,
    length: u32,
    id: u64,
) -> c_int {
    if fence.is_set() {
        return refused();
    }
    let mut entry = ibv::ibv_sge {
        addr: bytes.expose_provenance() as u64,
        length,
        lkey,
    };
    let mut request = ibv::ibv_recv_wr {
        wr_id: id,
        next: ptr::null_mut(),
        sg_list: &mut entry,
        num_sge: 1,
    };
    let mut bad = ptr::null_mut();
    // SAFETY: as in send().
    unsafe { ibv::post_recv(qp, &mut request, &mut bad) }
}

/// The handles one queue pair's posts and polls use, borrowed from its
/// owner's view, and its slots: `message_bytes` each from the start of the
/// slab, in its first `data_bytes`, or the whole slab when that is zero. Its
/// `fence` is its lane's, which every copy of the queue shares.
#[derive(Clone, Copy)]
pub(crate) struct Queue {
    pub(crate) qp: *mut ibv::ibv_qp,
    pub(crate) send: *mut ibv::ibv_cq,
    pub(crate) receive: *mut ibv::ibv_cq,
    /// The memory region's local key, which registration fixed.
    pub(crate) lkey: u32,
    pub(crate) slab: *mut u8,
    pub(crate) slab_bytes: usize,
    pub(crate) data_bytes: usize,
    pub(crate) message_bytes: u32,
    pub(crate) fence: *const Fence,
}
impl Queue {
    /// The view's queue pair, completion queues and slab, with the key of
    /// its memory region, zero without one, behind `fence`.
    ///
    /// # Safety
    /// The view's memory region is null or live, and `fence` stays live
    /// while the queue or any copy of it is used.
    pub(crate) unsafe fn new(
        view: &resources::Resources,
        message_bytes: u32,
        fence: *const Fence,
    ) -> Self {
        Self {
            qp: view.qp,
            send: view.send,
            receive: view.receive,
            // SAFETY: the caller's live region, or none.
            lkey: unsafe { view.mr.as_ref() }.map_or(0, |region| region.lkey),
            slab: view.slab.cast(),
            slab_bytes: view.slab_bytes,
            data_bytes: view.data_bytes,
            message_bytes,
            fence,
        }
    }
    #[inline]
    fn fence_ref(&self) -> &Fence {
        // SAFETY: new()'s caller keeps the fence live while the queue is used.
        unsafe { &*self.fence }
    }
    /// Fences the lane: nothing posts on this queue pair again.
    pub(crate) fn fence(&self) {
        self.fence_ref().set();
    }
    pub(crate) fn fenced(&self) -> bool {
        self.fence_ref().is_set()
    }
    /// Names a refused or failed post on stderr: `call` failed, or the lane
    /// is fenced.
    #[cold]
    #[inline(never)]
    fn post_failed(&self, call: &str) {
        if self.fenced() {
            report(format_args!("{call} refused: the RDMA lane is fenced"));
        } else {
            report(format_args!("{call} failed"));
        }
    }
    #[inline]
    fn slot(&self, index: u32) -> *mut u8 {
        self.slab
            .wrapping_add(index as usize * self.message_bytes as usize)
    }
    /// One signaled SEND of `length` bytes at `bytes` with work ID `id`.
    ///
    /// # Safety
    /// As for send().
    #[inline]
    unsafe fn send(&self, bytes: *const u8, length: u32, id: u64) -> c_int {
        // SAFETY: the caller's live queue pair and registered range.
        unsafe { send(self.qp, self.lkey, self.fence_ref(), bytes, length, id) }
    }
    /// One receive of `length` bytes into `bytes` with work ID `id`.
    ///
    /// # Safety
    /// As for receive().
    #[inline]
    unsafe fn receive(&self, bytes: *mut u8, length: u32, id: u64) -> c_int {
        // SAFETY: the caller's live queue pair and registered range.
        unsafe { receive(self.qp, self.lkey, self.fence_ref(), bytes, length, id) }
    }
    /// One unchained, signaled SEND per slot: messages `first`.. from slot
    /// `first_slot` on, each of its full slot, or with `lengths`, one per
    /// message, of the length it names. Err leaves errno: EINVAL, before
    /// anything is posted, for slots that do not all lie in the data slots;
    /// otherwise what librdma's refusal left, or ENOTCONN once the lane is
    /// fenced, named on stderr, with the requests before it posted.
    ///
    /// # Safety
    /// The queue pair, memory region and slab are live, and the slots hold
    /// complete frames that nothing writes until their SENDs complete.
    #[inline]
    pub(crate) unsafe fn post_sends(
        &self,
        first: u64,
        count: u32,
        first_slot: u32,
        lengths: Option<&[u32]>,
    ) -> Result<(), ()> {
        let data = if self.data_bytes == 0 {
            self.slab_bytes
        } else {
            self.data_bytes
        };
        // Dividing by a zero slot length gives no slots, as arm64 does.
        let slots = data.checked_div(self.message_bytes as usize).unwrap_or(0);
        if count == 0 || first_slot as usize > slots || count as usize > slots - first_slot as usize
        {
            set_errno(Errno(libc::EINVAL));
            return Err(());
        }
        let post = |index: u32, length: u32| {
            // SAFETY: a checked data slot holding a complete frame.
            let result = unsafe {
                self.send(
                    self.slot(first_slot + index),
                    length,
                    first.wrapping_add(index as u64),
                )
            };
            if result != 0 {
                self.post_failed("ibv_post_send");
                return Err(());
            }
            Ok(())
        };
        match lengths {
            Some(lengths) => {
                for (index, &length) in (0..count).zip(lengths) {
                    post(index, length)?;
                }
            }
            None => {
                for index in 0..count {
                    post(index, self.message_bytes)?;
                }
            }
        }
        Ok(())
    }
    /// One receive of a full slot per message `first`.., into the slots from
    /// the first. Err leaves the errno librdma's refusal left, or ENOTCONN
    /// once the lane is fenced, named on stderr.
    ///
    /// # Safety
    /// The queue pair, memory region and slab are live, and those slots are
    /// idle.
    pub(crate) unsafe fn post_receives(&self, first: u64, count: u32) -> Result<(), ()> {
        for index in 0..count {
            // SAFETY: the caller's idle slots.
            let result = unsafe {
                self.receive(
                    self.slot(index),
                    self.message_bytes,
                    first.wrapping_add(index as u64),
                )
            };
            if result != 0 {
                self.post_failed("ibv_post_recv");
                return Err(());
            }
        }
        Ok(())
    }
    /// The write ring's receive for message `sequence`: the first `length`
    /// bytes of slot `sequence % depth`, the message's exact length, which
    /// TN3205 requires the SEND to match. Thunderbolt holds the client's
    /// SEND until this receive exists, so posting a slot again the moment its
    /// message is committed is the only flow control the write stream needs.
    /// EIO, also left in errno, when librdma refuses it or the lane is
    /// fenced, named on stderr.
    ///
    /// # Safety
    /// As for post_receives(), for that slot; `depth` is not zero and
    /// `length` is at most a slot.
    #[inline]
    pub(crate) unsafe fn post_ring_receive(
        &self,
        sequence: u64,
        depth: u32,
        length: u32,
    ) -> Result<(), c_int> {
        let slot = (sequence % depth as u64) as u32;
        debug_assert!(length <= self.message_bytes);
        // SAFETY: the caller's idle slot.
        if unsafe { self.receive(self.slot(slot), length, sequence) } != 0 {
            self.post_failed("ibv_post_recv for write stream");
            set_errno(Errno(libc::EIO));
            return Err(libc::EIO);
        }
        Ok(())
    }
    /// One work request of `length` bytes at `bytes` with work ID `id`: a
    /// signaled SEND, or a receive. Zero, librdma's result when that is a
    /// positive errno, ENOTCONN once the lane is fenced, and otherwise errno,
    /// EIO when that is zero.
    ///
    /// # Safety
    /// The queue pair and memory region are live, and the range lies in the
    /// registered slab and stays untouched until its completion.
    #[inline]
    pub(crate) unsafe fn post(&self, send: bool, bytes: *mut u8, length: u32, id: u64) -> c_int {
        // SAFETY: the caller's registered range.
        let result = unsafe {
            if send {
                self.send(bytes, length, id)
            } else {
                self.receive(bytes, length, id)
            }
        };
        match result {
            0 => 0,
            result if result > 0 => result,
            _ => errno_or(libc::EIO),
        }
    }
    /// Accepts one completion of work requests `first`..`first + count`, at
    /// most 32: successful, in the expected direction, a receive of a full
    /// slot, and a work ID whose bit in `seen` is clear, which it sets. Any
    /// other completion is named on stderr and refused, and an error
    /// completion also fences the lane.
    ///
    /// # Safety
    /// `wc` is a record a poll returned: its status is set, and so are its
    /// opcode, work ID and, for a receive, its length when that is success.
    #[inline]
    pub(crate) unsafe fn accept(
        &self,
        wc: *const ibv::ibv_wc,
        first: u64,
        count: u32,
        receive: bool,
        seen: &mut u32,
    ) -> bool {
        // SAFETY: every returned record has its status.
        let status = unsafe { (*wc).status };
        // A failed completion defines neither opcode nor length; a successful
        // SEND's defines no length either.
        if status != ibv::IBV_WC_SUCCESS {
            self.fence();
            report(format_args!(
                "work completion failed: status={}",
                status_name(status)
            ));
            return false;
        }
        // SAFETY: a successful record defines its opcode and work ID, and a
        // receive its length.
        let (opcode, id) = unsafe { ((*wc).opcode, (*wc).wr_id) };
        let received = opcode & ibv::IBV_WC_RECV != 0;
        let bytes = if received {
            // SAFETY: as above.
            unsafe { (*wc).byte_len }
        } else {
            0
        };
        let bit = |id: u64| 1_u32.wrapping_shl((id - first) as u32);
        let valid = id >= first && id - first < count as u64 && *seen & bit(id) == 0;
        if received != receive || !valid || (receive && bytes != self.message_bytes) {
            report(format_args!(
                "work completion failed: status={} opcode={} wr_id={id} bytes={bytes}",
                status_name(status),
                opcode as c_int,
            ));
            return false;
        }
        *seen |= bit(id);
        true
    }
    /// One poll of the send CQ for up to TLShareDepth completions, never
    /// waiting: each must be a successful SEND of the `count` messages from
    /// `first`, at most TLShareDepth, whose bit in `seen` is clear, which it
    /// sets. EINVAL for a count of zero or above TLShareDepth; EIO for a
    /// failed poll, which fences the lane, or any other completion, named on
    /// stderr.
    ///
    /// # Safety
    /// The send CQ is live and this thread is its only consumer.
    #[inline]
    pub(crate) unsafe fn poll_sends(&self, first: u64, count: u32, seen: &mut u32) -> c_int {
        if count == 0 || count as usize > DEPTH {
            return libc::EINVAL;
        }
        let mut completions = [const { MaybeUninit::<ibv::ibv_wc>::uninit() }; DEPTH];
        // SAFETY: the caller's live queue, and room for DEPTH records.
        let found =
            unsafe { ibv::poll_cq(self.send, DEPTH as c_int, completions.as_mut_ptr().cast()) };
        if found < 0 || found as usize > DEPTH {
            self.fence();
            report(format_args!("ibv_poll_cq failed"));
            return libc::EIO;
        }
        for record in &completions[..found as usize] {
            // SAFETY: a record the poll returned.
            if !unsafe { self.accept(record.as_ptr(), first, count, false, seen) } {
                return libc::EIO;
            }
        }
        0
    }
    /// Waits until each of work requests `first`..`first + count`, at most
    /// 32, completed once, on the receive CQ when `receive` and otherwise on
    /// the send CQ, polling sixteen at a time. It fails with EINTR in errno
    /// once `stop` is requested, which it checks before every poll, and,
    /// after every 1024 polls that find nothing, with ENOTCONN once the lane
    /// is fenced, with `live`'s errno when that is not zero or once
    /// COMPLETION_TIMEOUT passed. A failed poll, a completion accept()
    /// refuses and the timeout are named on stderr and leave errno as they
    /// found it. A stop, a failed poll, an error completion and a closed
    /// channel fence the lane.
    ///
    /// # Safety
    /// The completion queue is live and this thread is its only consumer.
    pub(crate) unsafe fn poll_completions(
        &self,
        first: u64,
        count: u32,
        receive: bool,
        stop: Stop,
        mut live: impl FnMut() -> c_int,
    ) -> Result<(), ()> {
        let queue = if receive { self.receive } else { self.send };
        let (mut completed, mut empty, mut seen) = (0, 0, 0);
        let deadline = monotonic() + COMPLETION_TIMEOUT;
        while completed < count {
            if stop.requested() {
                self.fence();
                set_errno(Errno(libc::EINTR));
                return Err(());
            }
            let mut completions = [const { MaybeUninit::<ibv::ibv_wc>::uninit() }; PROOF_POLL];
            // SAFETY: the caller's live queue, and room for PROOF_POLL records.
            let found = unsafe {
                ibv::poll_cq(queue, PROOF_POLL as c_int, completions.as_mut_ptr().cast())
            };
            if found < 0 || found as usize > PROOF_POLL {
                self.fence();
                report(format_args!("ibv_poll_cq failed"));
                return Err(());
            }
            for record in &completions[..found as usize] {
                // SAFETY: a record the poll returned.
                if !unsafe { self.accept(record.as_ptr(), first, count, receive, &mut seen) } {
                    return Err(());
                }
                completed += 1;
            }
            if found != 0 {
                empty = 0;
                continue;
            }
            empty += 1;
            if empty >= CHECK_POLLS {
                empty = 0;
                if self.fenced() {
                    set_errno(Errno(libc::ENOTCONN));
                    return Err(());
                }
                let closed = live();
                if closed != 0 {
                    self.fence();
                    set_errno(Errno(closed));
                    return Err(());
                }
                if monotonic() >= deadline {
                    report(format_args!("completion timeout"));
                    return Err(());
                }
            }
        }
        Ok(())
    }
}

const _: () = assert!(protocol::TLShareDepth <= 32);

#[cfg(test)]
#[path = "queue_tests.rs"]
mod tests;
