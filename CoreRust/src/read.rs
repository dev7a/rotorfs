//! A lane's server read transactions. One loop on the lane thread posts and
//! completes each window pass's groups of up to TLShareDepth messages, one
//! bank per group: a message goes on the wire as soon as it is prepared and
//! every SEND of the group before it completed. A group's messages are
//! prepared by the lane thread between its polls and by up to `helpers`
//! libdispatch workers, which the serving Mac's fastReads setting allows. The
//! loop takes the lane's uplink frames as they arrive: a pass's READ_ACK,
//! acted on once the pass's last SEND completed, and a batch's successor BATCH,
//! admitted while the batch is in flight. The successor's first group is
//! prepared in the free bank and goes on the wire right after the final group
//! of the pass in progress; it becomes the current transaction when that
//! pass's ACK advances. The lane reads files with pread and posts and polls
//! its queue pair itself (queue.rs). The Rust server resource owner keeps
//! registered storage alive until DMA retirement, including after failure.
use crate::{
    frame::DataHeader,
    pace,
    protocol::{
        self, TLShareDataMagic, TLShareDepth, TLShareMaximumReadBytes, TLShareMaximumReadLanes,
        TLShareMaximumRetries, TLSharePayloadBytes, TLShareProtocolVersion,
        TLShareReadBatchMaximum, TLShareReadStripeBytes, TLShareRefusalMagic, TLShareUplinkBatch,
        TLShareUplinkRead, TLShareUplinkReadAck, TLShareWindowMessages, Uplink,
    },
    queue::{self, Queue, Stop},
    read_advice::{self, Advice},
    read_profile::{self, ServerReadPhases},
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

/// The banks of `TLShareDepth` slots a share server lane's read slab holds.
#[allow(non_upper_case_globals)]
pub(crate) const RotorFSReadBankCount: c_int = 2;

/// A transaction's error and the stage that met it.
pub(crate) type Failure = (c_int, &'static CStr);

/// How a transaction ended, for its telemetry and the server read profile.
pub(crate) struct Finished<'p> {
    pub(crate) id: u64,
    pub(crate) batch: bool,
    /// Batch entries, or a READ's data frames.
    pub(crate) messages: u64,
    pub(crate) bytes: u64,
    pub(crate) failure: Option<Failure>,
    /// The lane thread's time from the transaction becoming current to its end.
    pub(crate) phases: &'p ServerReadPhases,
}

/// The lane as its read transactions see it: the uplink receive U, whose
/// frames the lane loop takes one poll at a time; the server's checks of a
/// successor batch; and where a transaction's outcome goes. Every wait ends
/// with the lane's TLS channel or a deadline.
pub(crate) trait Control {
    /// One take of U, never waiting: U is reposted and the frame's sequence
    /// and request order are checked. Ok(None) while U is empty.
    fn poll(&mut self) -> Result<Option<Uplink>, c_int>;
    /// Ok while TLS is open and the lane runs.
    fn live(&self) -> Result<(), c_int>;
    fn clock(&self) -> f64;
    /// How long a group's SENDs may stay outstanding, and how long a pass's
    /// ACK may take after the pass's last completion.
    fn timeout(&self) -> f64;
    /// A successor BATCH's per-request checks: injected status, handle
    /// table, lane-local bounds, and read admission last. Err is the errno
    /// its refusal frames carry.
    fn admit(&mut self, frame: &Uplink) -> Result<Tx, c_int>;
    /// Read admission still holds.
    fn admitted(&self) -> bool;
    /// One transaction ended: telemetry and the profile on success, the read
    /// failure on error.
    fn finished(&mut self, outcome: &Finished<'_>);
}

/// Waits check liveness and their deadline once per this many polls without
/// progress, as the uplink's waits do.
const CHECK_POLLS: u32 = 1024;
const DEPTH: usize = TLShareDepth as usize;
/// The most messages of a READ that take advice: a maximum READ's.
const READ_ADVISED_MESSAGES: u64 = TLShareMaximumReadBytes as u64 / TLSharePayloadBytes as u64;

/// A lane's read resources, borrowed for a transaction: its queue pair,
/// whose send CQ only the lane thread polls, two registered banks of `depth`
/// slots, and staging for one group's messages, disjoint from the slab. The
/// Rust server owns the allocations, resources and descriptors throughout.
/// DMA reads only posted slots, and a slot is written only while no SEND of
/// it is outstanding, by the one thread preparing its message: the lane
/// thread or one of the libdispatch workers the serving Mac's fastReads
/// setting allows (RotorFSServerHostConfig.fastReads; none when it is off). Each message
/// passes through its own staging range. Once a transaction ended, no helper
/// touches these buffers. A read interrupted once `stop` is requested fails.
pub(crate) struct ReadContext {
    pub(crate) queue: Queue,
    pub(crate) stop: Stop,
    pub(crate) slab: *mut u8,
    pub(crate) slab_bytes: usize,
    pub(crate) staging: *mut u8,
    pub(crate) staging_bytes: usize,
    pub(crate) message_bytes: u32,
    pub(crate) depth: u32,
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

/// One message of a group: where its payload comes from, which staging range
/// it passes through and which slot it fills.
#[derive(Clone, Copy, Default)]
struct Part {
    descriptor: c_int,
    /// Lane-local logical file offset, which the data header also names.
    offset: u64,
    length: usize,
    /// Start of this part's range in the staging buffer.
    scratch: usize,
    slot: usize,
    sequence: u64,
}

fn mask(count: u32) -> u32 {
    (1 << count) - 1
}

/// The posted SENDs of one group: messages [first, first + posted), and
/// which of them completed (bit i is message first + i).
#[derive(Default)]
struct Sends {
    first: u64,
    posted: u32,
    seen: u32,
    /// Each posted SEND's bytes on the wire.
    bytes: [u32; DEPTH],
    /// The earliest every posted SEND can have crossed the link (pace.rs).
    crossed: Option<Instant>,
    /// When the latest poll began, or the first post before any poll: no
    /// completion a later poll sees came before it.
    polled: Option<Instant>,
}
impl Sends {
    fn outstanding(&self) -> bool {
        self.seen != mask(self.posted)
    }
    /// Records `lengths`, the SENDs posted at `now` after the posted ones:
    /// `now` is taken before the post, so none started crossing earlier.
    /// They cross after those that are still outstanding.
    fn sent(&mut self, now: Instant, lengths: &[u32]) {
        let start = match self.crossed {
            Some(crossed) if self.outstanding() => crossed.max(now),
            _ => now,
        };
        let total = lengths.iter().map(|&length| u64::from(length)).sum();
        self.crossed = Some(pace::crossed(start, total));
        self.polled.get_or_insert(now);
        self.bytes[self.posted as usize..][..lengths.len()].copy_from_slice(lengths);
        self.posted += lengths.len() as u32;
    }
    /// One poll of the send CQ, never waiting. A completion it sees came
    /// after the previous poll began, so the SENDs still outstanding cross
    /// no sooner than their bytes after that.
    fn poll(&mut self, queue: &Queue, phases: &mut ServerReadPhases) -> Result<(), c_int> {
        let started = Instant::now();
        let seen = self.seen;
        // SAFETY: the lane thread is its send CQ's only consumer.
        let error = unsafe { queue.poll_sends(self.first, self.posted, &mut self.seen) };
        phases.send_poll_ns += read_profile::elapsed_ns(started);
        phases.send_polls += 1;
        if self.seen != seen
            && let Some(anchor) = self.polled
        {
            let outstanding = (0..self.posted as usize)
                .filter(|&index| self.seen & 1 << index == 0)
                .map(|index| u64::from(self.bytes[index]))
                .sum();
            let crossed = pace::crossed(anchor, outstanding);
            self.crossed = Some(self.crossed.map_or(crossed, |old| old.max(crossed)));
        }
        self.polled = Some(started);
        if error == 0 { Ok(()) } else { Err(error) }
    }
    /// Polls until every posted SEND completed. Liveness and the deadline are
    /// checked once per CHECK_POLLS empty polls, as in the lane loop.
    fn settle(
        &mut self,
        queue: &Queue,
        control: &dyn Control,
        deadline: f64,
        phases: &mut ServerReadPhases,
    ) -> Result<(), c_int> {
        let mut empty = 0;
        while self.outstanding() {
            let seen = self.seen;
            self.poll(queue, phases)?;
            if self.seen != seen {
                empty = 0;
                continue;
            }
            empty += 1;
            if empty == CHECK_POLLS {
                empty = 0;
                control.live()?;
                if control.clock() >= deadline {
                    return Err(libc::ETIMEDOUT);
                }
            }
        }
        Ok(())
    }
}

/// When a group may go on the wire, once every SEND of the group before it
/// completed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Gate {
    /// The current transaction's pass, in order.
    Pass,
    /// A READ's next window's first group, prepared during this window's
    /// final group: only after this window's ACK advanced.
    Window,
    /// The successor's first group: right after the final group of the
    /// current pass, before that pass's ACK is acted on.
    First,
    /// The successor's second group: only once the successor is current.
    Promotion,
}

/// Up to TLShareDepth consecutive messages of one window pass. A group holds
/// its bank from the start of its fill until every SEND of it completed, or
/// until it is discarded, and posts its prepared parts in index order.
struct Group<'a> {
    /// Its preparation; None for a refused successor's frames, which the
    /// lane thread wrote whole before the group existed.
    fill: Option<Fill<'a>>,
    count: u32,
    bank: u32,
    sends: Sends,
    /// When a post last found none of its SENDs outstanding: their
    /// completion deadline starts then.
    since: f64,
    gate: Gate,
}
impl Group<'_> {
    /// The prepared parts after the posted ones, and the error of the part
    /// after them if its preparation failed.
    fn ready(&self) -> (u32, c_int) {
        let posted = self.sends.posted as usize;
        let Some(fill) = &self.fill else {
            return (self.count - self.sends.posted, 0);
        };
        let mut index = posted;
        while index < self.count as usize {
            match fill.result(index) {
                Some(0) => index += 1,
                Some(error) => return ((index - posted) as u32, error),
                None => break,
            }
        }
        ((index - posted) as u32, 0)
    }
    /// Every part was prepared: no thread uses the staging for this group.
    fn prepared(&self) -> bool {
        self.fill
            .as_ref()
            .is_none_or(|fill| (0..self.count as usize).all(|index| fill.result(index) == Some(0)))
    }
    fn completed(&self) -> bool {
        self.sends.posted == self.count && !self.sends.outstanding()
    }
}

/// A part's result while it is unclaimed or being prepared.
const PENDING: c_int = -1;
/// Set in a fill's claim count once no part may be claimed.
const STOPPED: usize = 1 << (usize::BITS - 1);

/// What a fill's helpers share with the lane thread. The fill and each helper
/// it dispatched hold a reference; the last one frees it.
struct Shared<'a> {
    /// Dereferenced only to prepare a claimed part, which its fill waits for
    /// before it ends. A helper that claims nothing may run after the
    /// transfer ended, and touches nothing but this state.
    transfer: *const Transfer<'a>,
    parts: [Part; DEPTH],
    count: usize,
    /// Parts claimed, in index order, with STOPPED once no more may be.
    claimed: AtomicUsize,
    /// PENDING until the part's fill_part returned, then 0 or its errno.
    done: [AtomicI32; DEPTH],
    /// Parts helpers prepared, each counted before its result is stored.
    helper_parts: AtomicU64,
}
// SAFETY: the last reference may drop on a helper; nothing in the state needs
// its creating thread.
unsafe impl Send for Shared<'_> {}
// SAFETY: claims and results are atomics. Each claimed part is prepared once,
// into its own staging range and slot, through pread, which permits
// concurrent calls; the transfer is otherwise only read.
unsafe impl Sync for Shared<'_> {}
impl Shared<'_> {
    fn claim(&self) -> Option<usize> {
        self.claimed
            .try_update(Relaxed, Relaxed, |claimed| {
                (claimed < self.count).then_some(claimed + 1)
            })
            .ok()
    }
    fn claimable(&self) -> bool {
        self.claimed.load(Relaxed) < self.count
    }
    /// Ends the claims; returns how many parts were claimed.
    fn stop(&self) -> usize {
        self.claimed.fetch_or(STOPPED, Relaxed) & !STOPPED
    }
    /// Prepares a claimed part and publishes its result, never PENDING. A
    /// failure also ends the claims: no part after it would be posted.
    fn prepare(&self, index: usize) {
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
    fn result(&self, index: usize) -> Option<c_int> {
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
/// writes only its own staging range and slot.
///
/// # Safety
/// A part's result is stored with Release after fill_part returned, that is,
/// after its payload copy, CRC and header; the lane thread loads it with
/// Acquire before it posts the part or reads its error. The post reads the
/// slot's header on the lane thread, so this pair is what makes a
/// helper's writes visible there. A fill holds its transfer, and dropping it
/// ends its claims and waits until every part claimed before that returned,
/// so the transfer and its descriptors, the staging and the slots outlive
/// every preparation; every exit of the lane loop and every discarded group
/// drops its fill. A helper that runs later claims nothing and only drops its
/// reference to the shared state, so a fill whose parts were all prepared
/// never waits for libdispatch to run its helpers.
struct Fill<'a> {
    shared: Arc<Shared<'a>>,
    transfer: Rc<Transfer<'a>>,
    /// Helpers prepare parts next to the lane thread.
    helpers: bool,
}
impl<'a> Fill<'a> {
    fn start(transfer: &Rc<Transfer<'a>>, parts: [Part; DEPTH], count: u32) -> Self {
        let shared = Arc::new(Shared {
            transfer: Rc::as_ptr(transfer),
            parts,
            count: count as usize,
            claimed: AtomicUsize::new(0),
            done: [const { AtomicI32::new(PENDING) }; DEPTH],
            helper_parts: AtomicU64::new(0),
        });
        let helpers = count.min(transfer.helpers);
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
                unsafe { dispatch_async_f(queue, context.cast_mut().cast(), help) };
            }
        }
        Self {
            shared,
            transfer: Rc::clone(transfer),
            helpers: !queue.is_null(),
        }
    }
}
impl<'a> std::ops::Deref for Fill<'a> {
    type Target = Shared<'a>;
    fn deref(&self) -> &Shared<'a> {
        &self.shared
    }
}
impl Drop for Fill<'_> {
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
        self.transfer.helped.fetch_add(helped, Relaxed);
    }
}

/// A helper's work: it prepares parts until none is left to claim.
unsafe extern "C" fn help(shared: *mut c_void) {
    // SAFETY: Fill::start gave this work one reference.
    let shared = unsafe { Arc::from_raw(shared.cast_const().cast::<Shared<'_>>()) };
    while let Some(index) = shared.claim() {
        shared.helper_parts.fetch_add(1, Relaxed);
        shared.prepare(index);
    }
}

/// The lane's read context, checked: two banks of TLShareDepth slots, and
/// staging for one group's parts, disjoint from them.
///
/// # Safety
/// The context obeys ReadContext's ownership contract. Buffer lengths name
/// actual, initialized, disjoint allocations.
unsafe fn checked<'a>(context: *const ReadContext) -> Result<&'a ReadContext, c_int> {
    // SAFETY: caller provides an aligned live context or null.
    let c = unsafe { context.as_ref() }.ok_or(libc::EINVAL)?;
    if c.slab.is_null()
        || c.staging.is_null()
        || c.depth as usize != DEPTH
        || (c.message_bytes as u64)
            < size_of::<protocol::TLShareDataHeader>() as u64 + TLSharePayloadBytes as u64
        || c.slab_bytes > isize::MAX as usize
        || c.slab_bytes / (c.message_bytes as usize) < RotorFSReadBankCount as usize * DEPTH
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

/// One transaction as the lane loop serves it.
struct Transfer<'a> {
    context: &'a ReadContext,
    tx: Tx,
    messages: u64,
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
    fn new(context: &'a ReadContext, tx: Tx, helpers: u32) -> Result<Self, c_int> {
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
                // One entry per message, as parts() cuts them, up to the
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

    fn batch(&self) -> bool {
        !self.tx.entries.is_empty()
    }

    fn bytes(&self) -> u64 {
        if self.batch() {
            self.tx.entries.iter().map(|e| u64::from(e.length)).sum()
        } else {
            self.tx.length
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

    /// Messages first..first+count as the parts that fill `bank` from its
    /// first slot, each through its own staging range.
    fn parts(&self, first: u64, count: u32, bank: u32) -> Result<[Part; DEPTH], c_int> {
        if count == 0 || count as usize > DEPTH || bank as u64 >= RotorFSReadBankCount as u64 {
            return Err(libc::EINVAL);
        }
        let mut parts = [Part::default(); DEPTH];
        for (index, part) in parts[..count as usize].iter_mut().enumerate() {
            let sequence = first + index as u64;
            let (descriptor, offset, length) = if self.tx.entries.is_empty() {
                let relative = sequence
                    .checked_mul(TLSharePayloadBytes as u64)
                    .filter(|&relative| relative < self.tx.length)
                    .ok_or(libc::EINVAL)?;
                let length = (self.tx.length - relative).min(TLSharePayloadBytes as u64);
                (self.tx.descriptor, self.tx.offset + relative, length)
            } else {
                let entry = usize::try_from(sequence)
                    .ok()
                    .and_then(|sequence| self.tx.entries.get(sequence))
                    .ok_or(libc::EINVAL)?;
                (entry.descriptor, entry.offset, entry.length as u64)
            };
            *part = Part {
                descriptor,
                offset,
                length: length as usize,
                scratch: index * TLSharePayloadBytes as usize,
                slot: bank as usize * DEPTH + index,
                sequence,
            };
        }
        Ok(parts)
    }

    /// The group of those messages, whose fill starts at once.
    fn group(
        self: &Rc<Self>,
        first: u64,
        count: u32,
        bank: u32,
        gate: Gate,
    ) -> Result<Group<'a>, c_int> {
        let parts = self.parts(first, count, bank)?;
        Ok(Group {
            fill: Some(Fill::start(self, parts, count)),
            count,
            bank,
            sends: Sends {
                first,
                ..Sends::default()
            },
            since: 0.,
            gate,
        })
    }

    /// Reads one part's payload into its staging range, then writes its slot:
    /// the header and payload, never the unsent rest of the slot. It may run
    /// on a helper thread.
    fn fill_part(&self, part: &Part) -> Result<(), c_int> {
        let c = self.context;
        // SAFETY: parts() bounded every part's range by the checked staging
        // allocation, which is disjoint from the slab; ranges never overlap,
        // and the one fill using them claims each part once.
        let scratch =
            unsafe { slice::from_raw_parts_mut(c.staging.add(part.scratch), part.length) };
        // An advised entry counts on its device until this pread returned.
        let advised = self
            .advice
            .as_ref()
            .and_then(|advice| advice.read(part.sequence as usize));
        let read = self.read_exact(part.descriptor, part.offset, scratch);
        if let Some(device) = advised {
            device.release();
        }
        read?;
        // SAFETY: parts() bounded the slot by the checked slab; only this
        // part's preparation writes it. No SEND of it is outstanding and no
        // Rust slice to it survives posting; other slots may have DMA readers.
        let slot = unsafe {
            slice::from_raw_parts_mut(
                c.slab.add(part.slot * c.message_bytes as usize),
                c.message_bytes as usize,
            )
        };
        // Product reads send only header + payload. Unsent registered-slot
        // padding stays untouched, including after a shorter retry/final frame.
        slot[size_of::<protocol::TLShareDataHeader>()
            ..size_of::<protocol::TLShareDataHeader>() + part.length]
            .copy_from_slice(scratch);
        DataHeader::new(self.tx.id, part.sequence, part.offset, part.length as u32)
            .sealed(scratch)
            .encode(slot);
        Ok(())
    }
}

/// The window pass from `start`: at most TLShareWindowMessages messages.
fn window(start: u64, messages: u64) -> (u64, u64) {
    (
        start,
        start + (messages - start).min(TLShareWindowMessages as u64),
    )
}

/// The lane's successor batch, taken from U while the current batch is in
/// flight.
struct Next<'a> {
    kind: NextKind<'a>,
    /// Messages of it given to groups: its first group exists once nonzero.
    filled: u64,
    /// The retry of the pass it followed dropped it: only its first group is
    /// still sent, into the receives the client posted for it.
    dropped: bool,
}
enum NextKind<'a> {
    Admitted(Rc<Transfer<'a>>),
    /// Its refusal frames, as (logical offset, payload bytes), and errno.
    Refused {
        id: u64,
        frames: Vec<(u64, u32)>,
        status: c_int,
    },
}
impl Next<'_> {
    fn id(&self) -> u64 {
        match &self.kind {
            NextKind::Admitted(transfer) => transfer.tx.id,
            NextKind::Refused { id, .. } => *id,
        }
    }
    /// Refused because read admission was revoked: the lane ends after it.
    fn revoked(&self) -> bool {
        matches!(self.kind, NextKind::Refused { status, .. } if status == libc::EACCES)
    }
}

/// How the lane loop left its transactions.
#[derive(Clone, Copy)]
enum Served {
    /// The lane is idle again.
    Idle,
    /// Read admission was revoked: the lane ends with EACCES, as a refusal
    /// for it does, and no read failure is reported.
    Revoked,
}

/// The lane loop. At most two groups exist, each in its own bank: the one on
/// the wire, and the next in wire order, prepared or being prepared. One
/// group is filled at a time, by its fill's helpers and by the lane thread
/// between polls; only the lane thread posts and polls. U is polled on every
/// iteration while no ACK waits to be acted on; a pass's ACK is acted on
/// once every SEND of the pass completed.
struct Pipeline<'c, 'a> {
    context: &'a ReadContext,
    control: &'c mut dyn Control,
    cur: Rc<Transfer<'a>>,
    /// [start, end) of the current window pass.
    pass: (u64, u64),
    /// First message of the pass not yet given to a group.
    filled: u64,
    retries: u32,
    /// The current transaction's phases, since it became current.
    phases: ServerReadPhases,
    started: Instant,
    /// When the idle lane took the first transaction, until its first post.
    taken: Option<Instant>,
    /// When the final group of the current pass last completed, or a
    /// successor's whole first pass did before it became current: the next
    /// successor's first group goes on the wire after it.
    completed: Option<Instant>,
    /// The current transaction's outcome was reported.
    retired: bool,
    next: Option<Next<'a>>,
    /// The group whose SENDs are posted or being posted.
    wire: Option<Group<'a>>,
    queued: Option<Group<'a>>,
    /// The current pass's READ_ACK, as (status, next), taken before it can
    /// be acted on. U is not polled while it waits.
    inbox: Option<(u32, u64)>,
    /// When the lane found the pass complete with its ACK still missing.
    waiting: Option<f64>,
    /// Set once the transactions are over: only the refusal frames still on
    /// their way are sent before the loop returns this.
    ending: Option<Served>,
    /// Polls since the lane loop last made progress.
    idle: u32,
}

impl<'c, 'a> Pipeline<'c, 'a> {
    fn new(
        context: &'a ReadContext,
        control: &'c mut dyn Control,
        first: Transfer<'a>,
        taken: Instant,
    ) -> Self {
        let pass = window(0, first.messages);
        Self {
            context,
            control,
            cur: Rc::new(first),
            pass,
            filled: 0,
            retries: 0,
            phases: ServerReadPhases::default(),
            started: Instant::now(),
            taken: Some(taken),
            completed: None,
            retired: false,
            next: None,
            wire: None,
            queued: None,
            inbox: None,
            waiting: None,
            ending: None,
            idle: 0,
        }
    }

    fn serve(&mut self) -> Result<Served, Failure> {
        loop {
            self.step()?;
            if let Some(served) = self.ending {
                if self.wire.is_none() && self.queued.is_none() {
                    return Ok(served);
                }
                continue;
            }
            let Some((status, next)) = self.ack_ready() else {
                continue;
            };
            self.inbox = None;
            self.waiting = None;
            let (start, end) = self.pass;
            let messages = self.cur.messages;
            match read_ack(start, end, self.retries, status, next) {
                Ack::Advance if end < messages => {
                    // The next window's first group, prepared during this
                    // window's final group, starts the next pass. A failure to
                    // prepare it shows only now that it is needed.
                    self.filled = match self.queued.as_mut() {
                        Some(group) if group.gate == Gate::Window => {
                            group.gate = Gate::Pass;
                            next + group.count as u64
                        }
                        _ => next,
                    };
                    self.retries = 0;
                    self.pass = window(next, messages);
                }
                Ack::Advance => {
                    self.retire(None);
                    match self.next.take() {
                        None => return Ok(Served::Idle),
                        Some(Next {
                            kind: NextKind::Admitted(transfer),
                            filled,
                            ..
                        }) => {
                            // Admission is checked again once the batch
                            // before it is over; its first group may have
                            // left already.
                            if !self.control.admitted() {
                                return Ok(Served::Revoked);
                            }
                            self.promote(transfer, filled);
                        }
                        Some(refused) => {
                            self.ending = Some(if refused.revoked() {
                                Served::Revoked
                            } else {
                                Served::Idle
                            });
                            self.next = Some(refused);
                        }
                    }
                }
                Ack::Retry => {
                    // The successor's first group still goes out, into the
                    // receives the client absorbs; then it is dropped, and the
                    // client resends it under a new request ID. Everything
                    // else prepared for the failed pass is discarded.
                    if let Some(successor) = self.next.as_mut() {
                        successor.dropped = true;
                        if matches!(successor.kind, NextKind::Admitted(_)) {
                            self.phases.successors_abandoned += 1;
                        }
                        if successor.revoked() {
                            self.ending = Some(Served::Revoked);
                        }
                        // Gone at once if its first group's SENDs completed.
                        if [&self.wire, &self.queued]
                            .into_iter()
                            .flatten()
                            .all(|group| group.gate != Gate::First)
                        {
                            self.next = None;
                        }
                    }
                    if self
                        .queued
                        .as_ref()
                        .is_some_and(|group| group.gate != Gate::First)
                    {
                        self.queued = None;
                    }
                    self.retries += 1;
                    self.filled = next;
                    self.pass = window(next, messages);
                }
                Ack::Reject => {
                    let error = if status as u64 == libc::EBADMSG as u64 {
                        libc::EBADMSG as u64
                    } else {
                        libc::EPROTO as u64
                    };
                    return Err((error as c_int, c"read_ack_rejected"));
                }
            }
        }
    }

    /// Every group of the current pass completed; a READ's next window's
    /// first group or the successor's may be prepared or on the wire.
    fn passed(&self) -> bool {
        self.filled == self.pass.1
            && [&self.wire, &self.queued]
                .into_iter()
                .flatten()
                .all(|group| group.gate != Gate::Pass)
    }

    /// A successor's first group exists and is not wholly posted yet.
    fn first_pending(&self) -> bool {
        self.queued
            .as_ref()
            .is_some_and(|group| group.gate == Gate::First)
            || self
                .wire
                .as_ref()
                .is_some_and(|group| group.gate == Gate::First && group.sends.posted < group.count)
    }

    /// The pass's ACK, once it can be acted on: the pass completed, and the
    /// first group of a successor taken during it is posted, so that group
    /// precedes everything the lane does about the ACK.
    fn ack_ready(&self) -> Option<(u32, u64)> {
        let ack = self.inbox?;
        (self.passed()
            && self
                .next
                .as_ref()
                .is_none_or(|successor| successor.filled > 0)
            && !self.first_pending())
        .then_some(ack)
    }

    /// Reports the current transaction's outcome.
    fn retire(&mut self, failure: Option<Failure>) {
        self.retired = true;
        let t = &self.cur;
        self.phases.helper_parts = t.helped.load(Relaxed);
        self.phases.advised = t.advice.as_ref().map_or(0, |advice| advice.advised());
        self.phases.finish(self.started);
        self.control.finished(&Finished {
            id: t.tx.id,
            batch: t.batch(),
            messages: t.messages,
            bytes: t.bytes(),
            failure,
            phases: &self.phases,
        });
    }

    /// The successor becomes the current transaction: its groups, on the
    /// wire or prepared, are its first pass's.
    fn promote(&mut self, transfer: Rc<Transfer<'a>>, filled: u64) {
        for group in [&mut self.wire, &mut self.queued].into_iter().flatten() {
            group.gate = Gate::Pass;
        }
        self.pass = window(0, transfer.messages);
        self.filled = filled;
        self.retries = 0;
        self.cur = transfer;
        self.phases = ServerReadPhases::default();
        self.started = Instant::now();
        self.retired = false;
    }

    /// The lane loop's end: a failure is reported once every fill ended.
    fn close(mut self, served: Result<Served, Failure>) -> Result<(), c_int> {
        let failure = match served {
            Ok(Served::Idle) => return Ok(()),
            Ok(Served::Revoked) if self.retired => return Err(libc::EACCES),
            Ok(Served::Revoked) => (libc::EACCES, c"read_successor_refused"),
            Err(failure) => failure,
        };
        // Every fill ends before the transactions it reads.
        self.wire = None;
        self.queued = None;
        if self.retired {
            // The current transaction ended; the lane failed sending the
            // refusal frames of the successor behind it.
            if let Some(successor) = self.next.take() {
                self.control.finished(&Finished {
                    id: successor.id(),
                    batch: true,
                    messages: 0,
                    bytes: 0,
                    failure: Some(failure),
                    phases: &ServerReadPhases::default(),
                });
            }
        } else {
            self.next = None;
            self.retire(Some(failure));
        }
        Err(failure.0)
    }

    /// The next group to fill, in wire order: the pass's next group, a READ's
    /// next window's first, then the successor's first and second. A refused
    /// successor's frames are written at once.
    fn plan(&mut self) -> Result<Option<Group<'a>>, Failure> {
        let bank = self.wire.as_ref().map_or(0, |group| group.bank ^ 1);
        let (_, end) = self.pass;
        let messages = self.cur.messages;
        if self.filled < end {
            let count = (end - self.filled).min(TLShareDepth as u64) as u32;
            let group = self
                .cur
                .group(self.filled, count, bank, Gate::Pass)
                .map_err(|error| (error, c"read_prepare"))?;
            self.filled += count as u64;
            return Ok(Some(group));
        }
        if end < messages {
            let count = (messages - end).min(TLShareDepth as u64) as u32;
            return self
                .cur
                .group(end, count, bank, Gate::Window)
                .map(Some)
                .map_err(|error| (error, c"read_prepare"));
        }
        let Some(successor) = self.next.as_mut() else {
            return Ok(None);
        };
        match &successor.kind {
            NextKind::Admitted(transfer)
                if successor.filled == 0
                    || (!successor.dropped && successor.filled < transfer.messages) =>
            {
                let gate = if successor.filled == 0 {
                    Gate::First
                } else {
                    Gate::Promotion
                };
                let count = (transfer.messages - successor.filled).min(TLShareDepth as u64) as u32;
                let group = transfer
                    .group(successor.filled, count, bank, gate)
                    .map_err(|error| (error, c"read_successor_prepare"))?;
                successor.filled += count as u64;
                Ok(Some(group))
            }
            NextKind::Refused { id, frames, status } if successor.filled == 0 => {
                // SAFETY: `bank` holds no group, so no SEND of it is
                // outstanding and no thread writes it.
                unsafe { refusal(self.context, bank, *id, frames, *status) }
                    .map_err(|error| (error, c"read_refusal_prepare"))?;
                successor.filled = frames.len() as u64;
                Ok(Some(Group {
                    fill: None,
                    count: frames.len() as u32,
                    bank,
                    sends: Sends::default(),
                    since: 0.,
                    gate: Gate::First,
                }))
            }
            _ => Ok(None),
        }
    }

    /// Acts on one uplink frame taken during a transaction. A READ_ACK for
    /// the current transaction waits in the inbox; a BATCH that follows the
    /// current batch is its successor, checked at once; anything else ends
    /// the lane.
    fn take(&mut self, frame: Uplink) -> Result<(), Failure> {
        let (kind, id) = (frame.kind as u64, self.cur.tx.id);
        if frame.ack_request != id {
            return Err((libc::EPROTO, c"read_uplink"));
        }
        if kind == TLShareUplinkReadAck as u64 {
            self.inbox = Some((frame.ack_status, frame.ack_next));
        } else if kind == TLShareUplinkBatch as u64 && self.cur.batch() && self.next.is_none() {
            // A successor is prepared with the helpers its chain started with.
            let (context, helpers) = (self.context, self.cur.helpers);
            let kind = match self
                .control
                .admit(&frame)
                .and_then(|tx| Transfer::new(context, tx, helpers))
            {
                Ok(transfer) => {
                    self.phases.successors += 1;
                    NextKind::Admitted(Rc::new(transfer))
                }
                Err(status) => NextKind::Refused {
                    id: frame.request,
                    frames: first_group(&frame),
                    status,
                },
            };
            self.next = Some(Next {
                kind,
                filled: 0,
                dropped: false,
            });
        } else {
            return Err((libc::EPROTO, c"read_uplink"));
        }
        Ok(())
    }

    /// One lane-loop iteration: one send CQ poll, posting, one uplink poll,
    /// at most one part prepared on the lane thread, and the liveness check.
    /// It never blocks longer than one part or one successor's checks.
    fn step(&mut self) -> Result<(), Failure> {
        let context = self.context;
        let mut progress = false;
        if let Some(group) = self.wire.as_mut() {
            if group.sends.outstanding() {
                let seen = group.sends.seen;
                group
                    .sends
                    .poll(&context.queue, &mut self.phases)
                    .map_err(|error| (error, c"read_send_completion"))?;
                progress = group.sends.seen != seen;
            }
            if group.completed() {
                let gate = group.gate;
                self.wire = None;
                // A dropped successor is gone once its first group's
                // frames went out.
                if gate == Gate::First && self.next.as_ref().is_some_and(|next| next.dropped) {
                    self.next = None;
                }
                // The pass's final group completed: an admitted successor's
                // first group goes next, at once if its first part is ready.
                // A successor whose first group is its whole first pass
                // completes that pass before it becomes current.
                let last = match gate {
                    Gate::Pass => self.passed(),
                    Gate::First => self.next.as_ref().is_some_and(|next| {
                        matches!(&next.kind, NextKind::Admitted(transfer)
                            if !next.dropped && next.filled == window(0, transfer.messages).1)
                    }),
                    _ => false,
                };
                if last {
                    self.completed = Some(Instant::now());
                    if self
                        .queued
                        .as_ref()
                        .filter(|group| group.gate == Gate::First)
                        .and_then(|group| group.fill.as_ref())
                        .is_some_and(|fill| fill.result(0) == Some(0))
                    {
                        self.phases.successors_ready += 1;
                    }
                }
            }
        }
        // A group goes on the wire once every SEND of the one before it
        // completed, and each of its parts as soon as it is prepared.
        if self.wire.is_none()
            && self
                .queued
                .as_ref()
                .is_some_and(|group| matches!(group.gate, Gate::Pass | Gate::First))
        {
            self.wire = self.queued.take();
        }
        if let Some(group) = self.wire.as_mut() {
            let (ready, failed) = group.ready();
            if ready > 0 {
                let successor = group.gate == Gate::First && group.fill.is_some();
                let first = group.sends.posted == 0;
                post(context, &*self.control, group, ready, &mut self.phases)
                    .map_err(|error| (error, c"read_send_post"))?;
                // An admitted successor's first post ends its boundary, timed
                // from the final completion of the pass it follows. The
                // lane's first post ends the cold start of the transaction
                // it took when idle.
                if successor
                    && first
                    && let Some(completed) = self.completed.take()
                {
                    self.phases.boundary_ns += read_profile::elapsed_ns(completed);
                }
                if let Some(taken) = self.taken.take() {
                    self.phases.cold_first_post_ns = read_profile::elapsed_ns(taken);
                }
                progress = true;
            } else if failed != 0 {
                // The parts before the failed one are posted: their SENDs
                // complete before the lane fails. The failure ended the
                // fill's claims, and dropping the pipeline waits for the parts
                // still being prepared.
                let deadline = group.since + self.control.timeout();
                group
                    .sends
                    .settle(&context.queue, &*self.control, deadline, &mut self.phases)
                    .map_err(|error| (error, c"read_send_completion"))?;
                let stage = if group.gate == Gate::First {
                    c"read_successor_prepare"
                } else {
                    c"read_prepare"
                };
                return Err((failed, stage));
            }
        }
        let sending = self
            .wire
            .as_ref()
            .is_some_and(|group| group.sends.outstanding());
        // U, while no ACK waits: the ACK, or a successor that follows it.
        if self.inbox.is_none() && self.ending.is_none() {
            let started = Instant::now();
            let polled = self.control.poll();
            let elapsed = read_profile::elapsed_ns(started);
            if sending {
                self.phases.send_poll_ns += elapsed;
            } else {
                self.phases.ack_poll_ns += elapsed;
                self.phases.ack_polls += 1;
            }
            if let Some(frame) = polled.map_err(|error| (error, c"read_uplink"))? {
                self.take(frame)?;
                progress = true;
            }
        }
        // The next group's fill starts in the free bank once every part of
        // the wire group was prepared.
        if self.ending.is_none()
            && self.queued.is_none()
            && self.wire.as_ref().is_none_or(|group| group.prepared())
        {
            self.queued = self.plan()?;
        }
        // The lane thread prepares a part of the group being filled: always
        // without helpers, and with them only while no SEND is outstanding,
        // when it has nothing else to watch.
        if let Some(fill) = [self.wire.as_ref(), self.queued.as_ref()]
            .into_iter()
            .flatten()
            .filter_map(|group| group.fill.as_ref())
            .find(|fill| fill.claimable() && !(fill.helpers && sending))
            && let Some(index) = fill.claim()
        {
            let started = Instant::now();
            fill.prepare(index);
            self.phases.prepare_ns += read_profile::elapsed_ns(started);
            self.phases.prepare_calls += 1;
            progress = true;
        }
        if progress {
            self.idle = 0;
            return Ok(());
        }
        // An iteration is idle while the wire group's SENDs are outstanding,
        // helpers prepare the parts the lane waits for, or the pass's ACK has
        // not arrived. The SENDs and the ACK have deadlines; preparing a part
        // has none, as when the lane thread prepares it itself. Once every
        // part of the wire group is posted, the lane has nothing to do until
        // its SENDs crossed the link, and sleeps through that (pace.rs),
        // except while a batch's successor may still arrive: its first group
        // must be prepared by the time this pass's final group crossed.
        if let Some(group) = self.wire.as_ref()
            && !(self.cur.batch() && self.next.is_none())
            && group.sends.posted == group.count
            && group.sends.outstanding()
            && let Some(crossed) = group.sends.crossed
        {
            pace::nap(crossed);
        }
        self.idle += 1;
        if self.idle == CHECK_POLLS {
            self.idle = 0;
            let stage = if sending {
                c"read_send_completion"
            } else {
                c"read_uplink"
            };
            self.control.live().map_err(|error| (error, stage))?;
            let (now, timeout) = (self.control.clock(), self.control.timeout());
            if let Some(group) = self.wire.as_ref()
                && sending
                && now >= group.since + timeout
            {
                return Err((libc::ETIMEDOUT, stage));
            }
            if !sending && self.ending.is_none() && self.inbox.is_none() && self.passed() {
                let since = *self.waiting.get_or_insert(now);
                if now >= since + timeout {
                    return Err((libc::ETIMEDOUT, stage));
                }
            }
        }
        Ok(())
    }
}

/// Posts `count` prepared parts of a group after the posted ones, together:
/// Group::ready loaded each one's result with Acquire.
fn post(
    c: &ReadContext,
    control: &dyn Control,
    group: &mut Group<'_>,
    count: u32,
    phases: &mut ServerReadPhases,
) -> Result<(), c_int> {
    let posted = group.sends.posted;
    let started = Instant::now();
    let mut lengths = [0; DEPTH];
    // SAFETY: these slots hold prepared frames, visible here (Fill's
    // ordering), and no live Rust slice, and no SEND of another group is
    // outstanding; the device reads them until their completions or
    // quiescence. A group fills its bank from the bank's first slot.
    let error = unsafe {
        post_sends(
            c,
            group.sends.first + posted as u64,
            count,
            group.bank * TLShareDepth as u32 + posted,
            &mut lengths,
        )
    };
    phases.post_ns += read_profile::elapsed_ns(started);
    phases.send_posts += 1;
    if error != 0 {
        return Err(error);
    }
    if !group.sends.outstanding() {
        group.since = control.clock();
    }
    group.sends.sent(started, &lengths[..count as usize]);
    Ok(())
}

/// Sends the frames prepared in `count` slots from `slot`, messages
/// `sequence`..: one unchained, signaled SEND per slot of its header and
/// payload, never the unsent rest of its registered slot. EINVAL for slots
/// outside the data banks, and EPROTO for a slot that does not hold the data
/// or refusal frame of its message, both before anything is posted; then
/// librdma's errno, or EIO. `lengths` receives each SEND's length.
///
/// # Safety
/// The lane's queue pair and slab are live, and the slots hold complete
/// frames, visible to this thread, that nothing writes until their SENDs
/// complete.
#[inline]
unsafe fn post_sends(
    c: &ReadContext,
    sequence: u64,
    count: u32,
    slot: u32,
    lengths: &mut [u32; DEPTH],
) -> c_int {
    let q = &c.queue;
    let data = if q.data_bytes == 0 {
        q.slab_bytes
    } else {
        q.data_bytes
    };
    let header = size_of::<protocol::TLShareDataHeader>();
    let message = q.message_bytes as usize;
    if q.slab.is_null()
        || data > q.slab_bytes
        || message < header + 1
        || count == 0
        || count as usize > DEPTH
        || slot as usize > data / message
        || count as usize > data / message - slot as usize
    {
        return libc::EINVAL;
    }
    for (index, length) in lengths[..count as usize].iter_mut().enumerate() {
        // Data frames and refusal frames share their leading fields.
        // SAFETY: a checked slot of the data banks holding a prepared frame
        // whose header no thread writes now.
        let frame =
            unsafe { slice::from_raw_parts(q.slab.add((slot as usize + index) * message), header) };
        let word = |at: usize| u32::from_be_bytes(frame[at..at + 4].try_into().unwrap());
        let (magic, payload) = (word(0) as u64, word(32));
        if (magic != TLShareDataMagic as u64 && magic != TLShareRefusalMagic as u64)
            || word(4) as u64 != TLShareProtocolVersion as u64
            || u64::from_be_bytes(frame[16..24].try_into().unwrap())
                != sequence.wrapping_add(index as u64)
            || payload == 0
            || payload as u64 > TLSharePayloadBytes as u64
            || payload as usize > message - header
        {
            return libc::EPROTO;
        }
        *length = (header + payload as usize) as u32;
    }
    // SAFETY: the checked, prepared slots, as above.
    match unsafe { q.post_sends(sequence, count, slot, Some(&lengths[..count as usize])) } {
        Ok(()) => 0,
        Err(()) => queue::errno_or(libc::EIO),
    }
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

#[derive(Debug, PartialEq, Eq)]
enum Ack {
    Advance,
    Retry,
    Reject,
}
fn read_ack(start: u64, end: u64, retries: u32, status: u32, next: u64) -> Ack {
    if status == 0 && next == end {
        Ack::Advance
    } else if status as u64 == libc::EBADMSG as u64
        && next >= start
        && next < end
        && (retries as u64) < TLShareMaximumRetries as u64
    {
        Ack::Retry
    } else {
        Ack::Reject
    }
}

/// Serves `first`, which the idle lane took from U at `taken`, and every
/// successor its batches bring, until the lane is idle again (Ok) or ends
/// (Err), with `helpers` libdispatch workers preparing each group's messages
/// besides the lane thread (0: the lane thread alone). `finished` reports
/// each transaction, the failure that ends the lane included.
///
/// # Safety
/// See ReadContext. Both banks start idle. The caller owns registered DMA
/// buffers through completion or proven quiescence, even after this call fails.
pub(crate) unsafe fn serve(
    context: *const ReadContext,
    first: Tx,
    taken: Instant,
    helpers: u32,
    control: &mut dyn Control,
) -> Result<(), c_int> {
    let (id, batch) = (first.id, !first.entries.is_empty());
    // SAFETY: the caller's synchronous context/resource contract.
    let transfer =
        unsafe { checked(context) }.and_then(|c| Ok((c, Transfer::new(c, first, helpers)?)));
    let (c, transfer) = match transfer {
        Ok(checked) => checked,
        Err(error) => {
            let stage = if batch {
                c"read_batch_prepare"
            } else {
                c"read_prepare"
            };
            control.finished(&Finished {
                id,
                batch,
                messages: 0,
                bytes: 0,
                failure: Some((error, stage)),
                phases: &ServerReadPhases::default(),
            });
            return Err(error);
        }
    };
    let mut pipeline = Pipeline::new(c, control, transfer, taken);
    let served = pipeline.serve();
    pipeline.close(served)
}

/// The receives a client posts for a read request before it can see the
/// server's answer, as (logical offset, payload bytes): a BATCH's first
/// TLShareDepth entries, or a READ's first TLShareDepth whole-payload
/// messages. A refusal fills exactly these.
pub(crate) fn first_group(request: &Uplink) -> Vec<(u64, u32)> {
    if request.kind as u64 != TLShareUplinkRead as u64 {
        return request
            .entries()
            .iter()
            .take(DEPTH)
            .map(|entry| (entry.offset, entry.length))
            .collect();
    }
    let payload = TLSharePayloadBytes as u64;
    (0..request.length.div_ceil(payload))
        .take(DEPTH)
        .map(|index| {
            let start = index * payload;
            (
                request.offset + start,
                (request.length - start).min(payload) as u32,
            )
        })
        .collect()
}

/// Writes one exact-length refusal frame for each of `frames` (logical
/// offset, payload bytes) into `bank` from its first slot: the frames that
/// fill the receives the client posted for the refused request's first group.
///
/// # Safety
/// The context was checked, and no SEND of `bank` is outstanding.
unsafe fn refusal(
    c: &ReadContext,
    bank: u32,
    id: u64,
    frames: &[(u64, u32)],
    status: c_int,
) -> Result<(), c_int> {
    if frames.is_empty()
        || frames.len() > DEPTH
        || bank as u64 >= RotorFSReadBankCount as u64
        || status <= 0
        || frames
            .iter()
            .any(|&(_, length)| length == 0 || length as u64 > TLSharePayloadBytes as u64)
    {
        return Err(libc::EINVAL);
    }
    for (index, &(offset, length)) in frames.iter().enumerate() {
        // SAFETY: the checked slab holds both banks, and no slice survives
        // the SEND that later borrows this slot.
        let slot = unsafe {
            slice::from_raw_parts_mut(
                c.slab
                    .add((bank as usize * DEPTH + index) * c.message_bytes as usize),
                c.message_bytes as usize,
            )
        };
        let frame = &mut slot[..size_of::<protocol::TLShareRefusalWire>() + length as usize];
        frame.fill(0);
        crate::protocol::encode_refusal(
            frame,
            id,
            index as u64,
            offset,
            length,
            status as u32,
            crate::crc::checksum,
        );
    }
    Ok(())
}

/// Answers a READ or BATCH that an idle lane refused: its refusal frames into
/// bank 0, then their SEND completions. The lane's queues are then exactly as
/// they were before the request.
///
/// # Safety
/// As for serve(): both banks are idle, and the caller owns registered DMA
/// buffers through completion or proven quiescence, even after failure.
pub(crate) unsafe fn refuse(
    context: *const ReadContext,
    id: u64,
    frames: &[(u64, u32)],
    status: c_int,
    control: &dyn Control,
) -> Result<(), Failure> {
    // SAFETY: the caller's synchronous context contract; bank 0 is idle.
    let c = unsafe {
        checked(context).and_then(|c| {
            refusal(c, 0, id, frames, status)?;
            Ok(c)
        })
    }
    .map_err(|error| (error, c"read_refusal_prepare"))?;
    let count = frames.len() as u32;
    // SAFETY: the prepared idle slots hold no live Rust slice; the device
    // reads them until completion or quiescence.
    let error = unsafe { post_sends(c, 0, count, 0, &mut [0; DEPTH]) };
    if error != 0 {
        return Err((error, c"read_refusal_post"));
    }
    let mut sends = Sends {
        posted: count,
        ..Sends::default()
    };
    let deadline = control.clock() + control.timeout();
    sends
        .settle(
            &c.queue,
            control,
            deadline,
            &mut ServerReadPhases::default(),
        )
        .map_err(|error| (error, c"read_refusal_completion"))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn ack_decisions_preserve_window_and_retry_bounds() {
        let (s, e) = (12, 24);
        for (retry, status, next, expected) in [
            (0, 0, e, Ack::Advance),
            (0, 0, s, Ack::Reject),
            (0, libc::EBADMSG as u32, s, Ack::Retry),
            (1, libc::EBADMSG as u32, s + 5, Ack::Retry),
            (0, libc::EBADMSG as u32, s - 1, Ack::Reject),
            (0, libc::EBADMSG as u32, e, Ack::Reject),
            (
                TLShareMaximumRetries as u32,
                libc::EBADMSG as u32,
                s,
                Ack::Reject,
            ),
            (0, libc::EIO as u32, s, Ack::Reject),
        ] {
            assert_eq!(read_ack(s, e, retry, status, next), expected);
        }
        assert_eq!(physical_offset(u64::MAX, 4, 3), None);
        assert_eq!(
            physical_offset(i64::MAX as u64, 1, 0),
            Some(i64::MAX as u64)
        );
    }
    #[test]
    fn read_refusal_geometry_matches_client_posting() {
        // A READ's client posts whole-payload messages; the last may be short.
        let p = TLSharePayloadBytes as u64;
        for (length, expected) in [
            (1, vec![(7, 1)]),
            (p, vec![(7, p)]),
            (2 * p + 5, vec![(7, p), (7 + p, p), (7 + 2 * p, 5)]),
            (30 * p - 5, vec![(7, p), (7 + p, p), (7 + 2 * p, p)]),
        ] {
            let read = Uplink {
                kind: TLShareUplinkRead,
                offset: 7,
                length,
                ..Uplink::default()
            };
            let expected: Vec<_> = expected.into_iter().map(|(o, n)| (o, n as u32)).collect();
            assert_eq!(first_group(&read), expected);
        }
        // A batch's client posts its first entries at their exact lengths.
        for count in [1, 2, 3, 12] {
            let mut batch = Uplink {
                kind: TLShareUplinkBatch,
                count,
                ..Uplink::default()
            };
            for (index, entry) in batch.entries[..count].iter_mut().enumerate() {
                *entry = crate::protocol::ReadBatchEntry {
                    handle: 1,
                    offset: 100 * index as u64,
                    length: 1 + index as u32,
                };
            }
            let expected: Vec<_> = (0..count.min(3))
                .map(|index| (100 * index as u64, 1 + index as u32))
                .collect();
            assert_eq!(first_group(&batch), expected);
        }
    }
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
        assert_eq!(physical_offset(0, 2, 2), None);
        assert_eq!(physical_offset(0, 0, 0), None);
    }
}

#[cfg(test)]
#[path = "read_tests.rs"]
mod transfer_tests;
