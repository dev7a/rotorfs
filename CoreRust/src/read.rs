//! What a lane's server reads are made of, whatever sends them
//! (cells/server_read.rs): an admitted transaction, checked against the lane
//! and cut into parts of up to TLSharePayloadBytes, with its read advice; the
//! one exact pread that brings a part into the lane's staging, through the
//! lane's stripe of the file; and a group's fill, which the lane thread and
//! the libdispatch workers the serving Mac's fastReads setting allows share.
//! The Rust server resource owner keeps the staging and the descriptors
//! alive through every fill.
use crate::{
    protocol::{
        TLRangeWindowMessages, TLShareDepth, TLShareMaximumReadBytes, TLShareMaximumReadLanes,
        TLSharePayloadBytes, TLShareReadBatchMaximum, TLShareReadStripeBytes,
    },
    queue::Stop,
    read_advice::{self, Advice},
    read_profile::ServerReadPhases,
};
use errno::errno;
use std::{
    ffi::{CStr, c_int, c_void},
    os::fd::OwnedFd,
    ptr,
    rc::Rc,
    slice,
    sync::{
        Arc,
        atomic::{
            AtomicI32, AtomicU64, AtomicUsize,
            Ordering::{Acquire, Relaxed, Release},
        },
    },
    thread,
    time::Instant,
};

/// A transaction's error and the stage that met it.
pub(crate) type Failure = (c_int, &'static CStr);

/// How a transaction ended, for its telemetry and the server read profile.
pub(crate) struct Finished<'p> {
    pub(crate) id: u64,
    pub(crate) batch: bool,
    /// Batch entries, or a READ's parts.
    pub(crate) messages: u64,
    pub(crate) bytes: u64,
    pub(crate) failure: Option<Failure>,
    /// The lane thread's time from the transaction becoming current to its end.
    pub(crate) phases: &'p ServerReadPhases,
}

/// The parts of one group.
pub(crate) const DEPTH: usize = TLShareDepth as usize;
/// The most parts of a READ that take advice: a maximum READ's.
const READ_ADVISED_MESSAGES: u64 = TLShareMaximumReadBytes as u64 / TLSharePayloadBytes as u64;

/// A lane's read resources, borrowed for a transaction: staging for one
/// group's parts, disjoint from the lane's registered slab, and the lane's
/// stripe of each file. The Rust server owns the allocations and descriptors
/// throughout. Each part passes through its own staging range, written by
/// the one thread preparing it: the lane thread or one of the libdispatch
/// workers the serving Mac's fastReads setting allows
/// (RotorFSServerHostConfig.fastReads; none when it is off). Once a
/// transaction ended, no helper touches the staging. A read interrupted once
/// `stop` is requested fails.
pub(crate) struct ReadContext {
    pub(crate) stop: Stop,
    pub(crate) slab: *mut u8,
    pub(crate) slab_bytes: usize,
    pub(crate) staging: *mut u8,
    pub(crate) staging_bytes: usize,
    pub(crate) lanes: u32,
    pub(crate) lane: u32,
}

#[derive(Clone, Copy)]
pub(crate) struct BatchEntry {
    pub(crate) descriptor: c_int,
    pub(crate) offset: u64,
    pub(crate) length: u32,
}

/// One admitted read transaction: a READ's lane-local range of `descriptor`,
/// or a BATCH's entries. `_fds` keeps the descriptors it reads open until it
/// ends.
pub(crate) struct Tx {
    pub(crate) id: u64,
    pub(crate) descriptor: c_int,
    pub(crate) offset: u64,
    pub(crate) length: u64,
    pub(crate) entries: Vec<BatchEntry>,
    /// The device whose worker advises its reads, a batch's entries or a
    /// READ's messages (read_advice.rs): the share's, when it is APFS; None
    /// for no advice.
    pub(crate) device: Option<u64>,
    pub(crate) _fds: Vec<OwnedFd>,
}

/// A part's result while it is unclaimed or being prepared.
const PENDING: c_int = -1;
/// Set in a fill's claim count once no part may be claimed.
const STOPPED: usize = 1 << (usize::BITS - 1);

/// What a fill prepares its parts through: one admitted transaction, as the
/// engine that sends it cuts it into parts.
///
/// # Safety
/// `fill_part` may run on a libdispatch worker, at once with the preparation
/// of the fill's other parts on other threads. It writes only its own part's
/// staging range and what the lane sends of that part, and reads nothing
/// that a thread writes while a fill runs.
pub(crate) unsafe trait Prepare {
    /// One part: where its payload comes from, which staging range it
    /// passes through and where it goes.
    type Part: Copy;
    /// Reads one part's payload into its staging range, then writes what the
    /// lane sends of it.
    fn fill_part(&self, part: &Self::Part) -> Result<(), c_int>;
    /// The transaction: it names the helpers of each fill and counts the
    /// parts they prepared.
    fn transfer(&self) -> &Transfer<'_>;
}

/// What a fill's helpers share with the lane thread. The fill and each helper
/// it dispatched hold a reference; the last one frees it.
pub(crate) struct Shared<P: Prepare> {
    /// Dereferenced only to prepare a claimed part, which its fill waits for
    /// before it ends. A helper that claims nothing may run after the
    /// transfer ended, and touches nothing but this state.
    transfer: *const P,
    pub(crate) parts: [P::Part; DEPTH],
    count: usize,
    /// Parts claimed, in index order, with STOPPED once no more may be.
    claimed: AtomicUsize,
    /// PENDING until the part's fill_part returned, then 0 or its errno.
    done: [AtomicI32; DEPTH],
    /// Parts helpers prepared, each counted before its result is stored.
    helper_parts: AtomicU64,
    /// What a helper calls once it published a part's result, so the lane
    /// thread, which may wait for that part with nothing else to watch,
    /// learns of it at once. It may run after the fill ended.
    notify: Option<Arc<dyn Fn() + Send + Sync>>,
}
// SAFETY: the last reference may drop on a helper; nothing in the state needs
// its creating thread.
unsafe impl<P: Prepare> Send for Shared<P> {}
// SAFETY: claims and results are atomics. Each claimed part is prepared once,
// into its own staging range and slots, through pread, which permits
// concurrent calls; the transfer is otherwise only read (Prepare).
unsafe impl<P: Prepare> Sync for Shared<P> {}
impl<P: Prepare> Shared<P> {
    pub(crate) fn claim(&self) -> Option<usize> {
        self.claimed
            .try_update(Relaxed, Relaxed, |claimed| {
                (claimed < self.count).then_some(claimed + 1)
            })
            .ok()
    }
    pub(crate) fn claimable(&self) -> bool {
        self.claimed.load(Relaxed) < self.count
    }
    /// Ends the claims; returns how many parts were claimed.
    fn stop(&self) -> usize {
        self.claimed.fetch_or(STOPPED, Relaxed) & !STOPPED
    }
    /// Prepares a claimed part and publishes its result, never PENDING. A
    /// failure also ends the claims: no part after it would be sent.
    pub(crate) fn prepare(&self, index: usize) {
        // SAFETY: the part is claimed, so its fill, which holds the transfer,
        // ends only after this preparation returned.
        let transfer = unsafe { &*self.transfer };
        let result = match transfer.fill_part(&self.parts[index]) {
            Ok(()) => 0,
            Err(error) => {
                self.stop();
                if error > 0 { error } else { libc::EIO }
            }
        };
        self.done[index].store(result, Release);
    }
    /// A part's result once its preparation returned.
    pub(crate) fn result(&self, index: usize) -> Option<c_int> {
        let result = self.done[index].load(Acquire);
        (result != PENDING).then_some(result)
    }
}

// libdispatch runs a fill's helpers.
unsafe extern "C" {
    fn dispatch_get_global_queue(identifier: isize, flags: usize) -> *mut c_void;
    fn dispatch_async_f(
        queue: *mut c_void,
        context: *mut c_void,
        work: unsafe extern "C" fn(*mut c_void),
    );
    fn qos_class_self() -> u32;
}

/// One group's preparation. Its parts are claimed in index order, each once,
/// by up to its transfer's `helpers` workers on libdispatch's global queue at
/// the lane thread's QoS and by the lane thread between its polls. A part
/// writes only its own staging range and slots.
///
/// # Safety
/// A part's result is stored with Release after fill_part returned, that is,
/// after its payload copies, CRCs and headers; the lane thread loads it with
/// Acquire before it sends the part or reads its error. Sending reads each
/// slot's header on the lane thread, so this pair is what makes a
/// helper's writes visible there. A fill holds its transfer, and dropping it
/// ends its claims and waits until every part claimed before that returned,
/// so the transfer and its descriptors, the staging and the slots outlive
/// every preparation; every exit of the lane loop and every discarded group
/// drops its fill. A helper that runs later claims nothing and only drops its
/// reference to the shared state, so a fill whose parts were all prepared
/// never waits for libdispatch to run its helpers.
pub(crate) struct Fill<P: Prepare> {
    shared: Arc<Shared<P>>,
    transfer: Rc<P>,
    /// Helpers prepare parts next to the lane thread.
    pub(crate) helpers: bool,
}
impl<P: Prepare> Fill<P> {
    /// The fill of `count` parts, whose helpers call `notify`, if given,
    /// each time one of them published a part.
    pub(crate) fn start(
        transfer: &Rc<P>,
        parts: [P::Part; DEPTH],
        count: u32,
        notify: Option<Arc<dyn Fn() + Send + Sync>>,
    ) -> Self {
        let shared = Arc::new(Shared {
            transfer: Rc::as_ptr(transfer),
            parts,
            count: count as usize,
            claimed: AtomicUsize::new(0),
            done: [const { AtomicI32::new(PENDING) }; DEPTH],
            helper_parts: AtomicU64::new(0),
            notify,
        });
        let helpers = count.min(transfer.transfer().helpers);
        let queue = if helpers == 0 {
            ptr::null_mut()
        } else {
            // SAFETY: a plain libdispatch call. Without a queue, the lane
            // thread prepares every part.
            unsafe { dispatch_get_global_queue(qos_class_self() as isize, 0) }
        };
        if !queue.is_null() {
            for _ in 0..helpers {
                let context = Arc::into_raw(Arc::clone(&shared));
                // SAFETY: the work owns this reference to the shared state.
                unsafe { dispatch_async_f(queue, context.cast_mut().cast(), help::<P>) };
            }
        }
        Self {
            shared,
            transfer: Rc::clone(transfer),
            helpers: !queue.is_null(),
        }
    }
}
impl<P: Prepare> std::ops::Deref for Fill<P> {
    type Target = Shared<P>;
    fn deref(&self) -> &Shared<P> {
        &self.shared
    }
}
impl<P: Prepare> Drop for Fill<P> {
    fn drop(&mut self) {
        // No part is claimed after this; a helper may still be preparing one
        // claimed before it.
        let claimed = self.stop();
        while (0..claimed).any(|index| self.result(index).is_none()) {
            thread::yield_now();
        }
        // Every claimed part's result was loaded with Acquire: each count of
        // a helper's part is visible.
        let helped = self.helper_parts.load(Relaxed);
        self.transfer.transfer().helped.fetch_add(helped, Relaxed);
    }
}

/// A helper's work: it prepares parts until none is left to claim, and
/// tells the lane thread of each once its result is published. The lane
/// thread's own parts need no word: it prepared them itself.
unsafe extern "C" fn help<P: Prepare>(shared: *mut c_void) {
    // SAFETY: Fill::start gave this work one reference.
    let shared = unsafe { Arc::from_raw(shared.cast_const().cast::<Shared<P>>()) };
    while let Some(index) = shared.claim() {
        shared.helper_parts.fetch_add(1, Relaxed);
        shared.prepare(index);
        if let Some(notify) = &shared.notify {
            notify();
        }
    }
}

/// The lane's read context, checked for what every read engine takes from it:
/// staging for one group's parts, disjoint from the registered slab.
///
/// # Safety
/// The context obeys ReadContext's ownership contract. Buffer lengths name
/// actual, initialized, disjoint allocations.
pub(crate) unsafe fn staged<'a>(context: *const ReadContext) -> Result<&'a ReadContext, c_int> {
    // SAFETY: caller provides an aligned live context or null.
    let c = unsafe { context.as_ref() }.ok_or(libc::EINVAL)?;
    if c.slab.is_null()
        || c.staging.is_null()
        || c.slab_bytes > isize::MAX as usize
        || c.staging_bytes > isize::MAX as usize
        || (c.staging_bytes as u64) < TLShareDepth as u64 * TLSharePayloadBytes as u64
    {
        return Err(libc::EINVAL);
    }
    let slab_end = (c.slab as usize)
        .checked_add(c.slab_bytes)
        .ok_or(libc::EINVAL)?;
    let scratch_end = (c.staging as usize)
        .checked_add(c.staging_bytes)
        .ok_or(libc::EINVAL)?;
    if (c.slab as usize) < scratch_end && (c.staging as usize) < slab_end {
        return Err(libc::EINVAL);
    }
    Ok(c)
}

/// One admitted transaction as a lane loop serves it: its range or entries,
/// checked against the lane, its read advice, and the staging its parts pass
/// through. A part is one message: a READ's next TLSharePayloadBytes, or one
/// batch entry.
pub(crate) struct Transfer<'a> {
    context: &'a ReadContext,
    pub(crate) tx: Tx,
    /// Its parts.
    pub(crate) messages: u64,
    /// Helper threads that prepare each of its groups besides the lane
    /// thread; 0 leaves every message to the lane thread.
    helpers: u32,
    /// Parts its fills' helpers prepared, added as each fill ends.
    helped: AtomicU64,
    /// Its read advice (read_advice.rs), when its Tx names a device.
    advice: Option<Arc<Advice>>,
}
impl Drop for Transfer<'_> {
    /// Advice ends before the transaction's descriptors close.
    fn drop(&mut self) {
        if let Some(advice) = &self.advice {
            advice.stop();
        }
    }
}

impl<'a> Transfer<'a> {
    /// Checks a transaction against the lane: a READ's range, or each batch
    /// entry and its stripe.
    pub(crate) fn new(context: &'a ReadContext, tx: Tx, helpers: u32) -> Result<Self, c_int> {
        let mut advice = None;
        let messages = if tx.entries.is_empty() {
            if tx.length == 0
                || tx.length > i64::MAX as u64
                || tx.offset > i64::MAX as u64 - tx.length
            {
                return Err(libc::EINVAL);
            }
            let messages = tx.length.div_ceil(TLSharePayloadBytes as u64);
            if let Some(device) = tx.device {
                // One entry per message, as source() cuts them, up to the
                // most a READ holds. A message whose physical offset
                // overflows fails at its pread: it and those after it go
                // unadvised.
                let payload = TLSharePayloadBytes as u64;
                let advised = (0..messages.min(READ_ADVISED_MESSAGES))
                    .map_while(|sequence| {
                        let relative = sequence * payload;
                        physical_ranges(
                            tx.offset + relative,
                            (tx.length - relative).min(payload),
                            context.lanes,
                            context.lane,
                        )
                        .map(|ranges| read_advice::Entry::new(tx.descriptor, ranges))
                    })
                    .collect();
                advice = Some(Advice::start(read_advice::device(device), advised));
            }
            messages
        } else {
            if tx.entries.len() > TLShareReadBatchMaximum as usize {
                return Err(libc::EINVAL);
            }
            let mut advised = Vec::new();
            for entry in &tx.entries {
                if entry.descriptor < 0
                    || entry.length == 0
                    || entry.length as u64 > TLSharePayloadBytes as u64
                    || entry.offset > i64::MAX as u64 - entry.length as u64
                {
                    return Err(libc::EINVAL);
                }
                if context.lanes > 1 {
                    physical_offset(
                        entry.offset + entry.length as u64 - 1,
                        context.lanes,
                        context.lane,
                    )
                    .ok_or(libc::EOVERFLOW)?;
                }
                if tx.device.is_some() {
                    let ranges = physical_ranges(
                        entry.offset,
                        entry.length as u64,
                        context.lanes,
                        context.lane,
                    )
                    .ok_or(libc::EOVERFLOW)?;
                    advised.push(read_advice::Entry::new(entry.descriptor, ranges));
                }
            }
            advice = tx
                .device
                .map(|device| Advice::start(read_advice::device(device), advised));
            tx.entries.len() as u64
        };
        Ok(Self {
            context,
            tx,
            messages,
            helpers,
            helped: AtomicU64::new(0),
            advice,
        })
    }

    pub(crate) fn batch(&self) -> bool {
        !self.tx.entries.is_empty()
    }

    fn bytes(&self) -> u64 {
        if self.batch() {
            self.tx.entries.iter().map(|e| u64::from(e.length)).sum()
        } else {
            self.tx.length
        }
    }

    /// The transaction's outcome, for whoever reports it: the parts its
    /// fills' helpers prepared and the advice the kernel took enter `phases`,
    /// which end now. Every fill of the transaction has ended.
    pub(crate) fn finished<'p>(
        &self,
        phases: &'p mut ServerReadPhases,
        started: Instant,
        failure: Option<Failure>,
    ) -> Finished<'p> {
        phases.helper_parts = self.helped.load(Relaxed);
        phases.advised = self.advice.as_ref().map_or(0, |advice| advice.advised());
        phases.finish(started);
        Finished {
            id: self.tx.id,
            batch: self.batch(),
            messages: self.messages,
            bytes: self.bytes(),
            failure,
            phases,
        }
    }

    fn read_exact(&self, descriptor: c_int, offset: u64, bytes: &mut [u8]) -> Result<(), c_int> {
        let c = self.context;
        let mut received = 0;
        while received < bytes.len() {
            let logical = offset + received as u64;
            let mut physical = logical;
            let mut length = bytes.len() - received;
            if c.lanes > 1 {
                physical = physical_offset(logical, c.lanes, c.lane).ok_or(libc::EOVERFLOW)?;
                length = length.min(
                    (TLShareReadStripeBytes as u64 - logical % TLShareReadStripeBytes as u64)
                        as usize,
                );
            }
            // SAFETY: the transaction keeps this descriptor open and lends
            // bounded scratch to synchronous pread. No registered SEND buffer
            // is modified here.
            let n = unsafe {
                libc::pread(
                    descriptor,
                    bytes[received..].as_mut_ptr().cast(),
                    length,
                    physical as libc::off_t,
                )
            };
            let error = if n < 0 { errno().0 } else { 0 };
            if n < 0 && error as u64 == libc::EINTR as u64 {
                if c.stop.requested() {
                    return Err(error);
                }
                continue;
            }
            if n < 0 {
                return Err(if error == 0 { libc::EIO } else { error });
            }
            if n == 0 || n as usize > length {
                return Err(libc::EIO);
            }
            received += n as usize;
        }
        Ok(())
    }

    /// Reads one part's payload, `length` bytes at lane-local `offset` of
    /// `descriptor`, into the staging range that starts at `scratch`, and
    /// lends it: one exact read, which the part's advice, entry `index` of
    /// the transaction's, counts on its device until it returned. It may run
    /// on a helper thread.
    ///
    /// # Safety
    /// The range lies in the context's checked staging, and nothing else
    /// reads or writes it while the bytes are lent: each part of the one
    /// fill that uses the staging has its own range, and is claimed once.
    pub(crate) unsafe fn stage(
        &self,
        index: usize,
        descriptor: c_int,
        offset: u64,
        scratch: usize,
        length: usize,
    ) -> Result<&[u8], c_int> {
        // SAFETY: the caller's range of the staging allocation, which is
        // disjoint from the slab.
        let bytes = unsafe { slice::from_raw_parts_mut(self.context.staging.add(scratch), length) };
        // An advised entry counts on its device until this pread returned.
        let advised = self.advice.as_ref().and_then(|advice| advice.read(index));
        let read = self.read_exact(descriptor, offset, bytes);
        if let Some(device) = advised {
            device.release();
        }
        read?;
        Ok(bytes)
    }

    /// Where part `message` comes from: its descriptor, the lane-local
    /// offset of its first byte and its bytes. EINVAL past the last part.
    pub(crate) fn source(&self, message: u64) -> Result<(c_int, u64, usize), c_int> {
        if self.tx.entries.is_empty() {
            let relative = message
                .checked_mul(TLSharePayloadBytes as u64)
                .filter(|&relative| relative < self.tx.length)
                .ok_or(libc::EINVAL)?;
            let length = (self.tx.length - relative).min(TLSharePayloadBytes as u64);
            Ok((
                self.tx.descriptor,
                self.tx.offset + relative,
                length as usize,
            ))
        } else {
            let entry = usize::try_from(message)
                .ok()
                .and_then(|message| self.tx.entries.get(message))
                .ok_or(libc::EINVAL)?;
            Ok((entry.descriptor, entry.offset, entry.length as usize))
        }
    }
}

/// The window pass from `start`: at most `TLRangeWindowMessages` messages
/// (24 MiB, 384 cells).
pub(crate) fn window(start: u64, messages: u64) -> (u64, u64) {
    (
        start,
        start + (messages - start).min(TLRangeWindowMessages as u64),
    )
}

/// The physical ranges of `length` bytes at lane-local `offset`, as
/// read_exact reads them: a second when they cross into the lane's next
/// stripe, which a payload, smaller than a stripe, crosses at most once.
fn physical_ranges(offset: u64, length: u64, lanes: u32, lane: u32) -> Option<[(u64, u64); 2]> {
    if lanes <= 1 {
        return Some([(offset, length), (0, 0)]);
    }
    let stripe = TLShareReadStripeBytes as u64;
    let first = length.min(stripe - offset % stripe);
    let second = if first == length {
        (0, 0)
    } else {
        (
            physical_offset(offset + first, lanes, lane)?,
            length - first,
        )
    };
    Some([(physical_offset(offset, lanes, lane)?, first), second])
}

fn physical_offset(logical: u64, lanes: u32, lane: u32) -> Option<u64> {
    if lanes == 0 || lanes as u64 > TLShareMaximumReadLanes as u64 || lane >= lanes {
        return None;
    }
    let value = (logical / TLShareReadStripeBytes as u64)
        .checked_mul(lanes as u64)?
        .checked_add(lane as u64)?
        .checked_mul(TLShareReadStripeBytes as u64)?
        .checked_add(logical % TLShareReadStripeBytes as u64)?;
    (value <= i64::MAX as u64).then_some(value)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn stripes_partition_the_file_and_map_both_ways() {
        let stripe = TLShareReadStripeBytes as u64;
        let sizes = [0, 1, stripe - 1, stripe, stripe + 1, 7 * stripe + 37];
        for lanes in 1..=TLShareMaximumReadLanes as u32 {
            for size in sizes.into_iter().chain([i64::MAX as u64, u64::MAX]) {
                let mut total = 0;
                for lane in 0..lanes {
                    let local = crate::lanes::lane_size(size, lanes, lane);
                    total += local;
                    if local != 0 && size <= i64::MAX as u64 {
                        let last = physical_offset(local - 1, lanes, lane).unwrap();
                        assert!(last < size);
                        assert_eq!(last / stripe % lanes as u64, lane as u64);
                    }
                }
                assert_eq!(total, size);
            }
            for physical in (0..9 * stripe).step_by(stripe as usize - 1) {
                let lane = (physical / stripe % lanes as u64) as u32;
                let logical = physical / (lanes as u64 * stripe) * stripe + physical % stripe;
                assert_eq!(physical_offset(logical, lanes, lane), Some(physical));
                let (part, local, _) = crate::lanes::read_part(physical, 1, lanes);
                assert_eq!((part as u32, local), (lane, logical));
            }
        }
        assert_eq!(physical_offset(i64::MAX as u64, 4, 3), None);
        assert_eq!(physical_offset(u64::MAX, 4, 3), None);
        assert_eq!(
            physical_offset(i64::MAX as u64, 1, 0),
            Some(i64::MAX as u64)
        );
        assert_eq!(physical_offset(0, 2, 2), None);
        assert_eq!(physical_offset(0, 0, 0), None);
    }
}

#[cfg(test)]
#[path = "read_tests.rs"]
mod transfer_tests;
