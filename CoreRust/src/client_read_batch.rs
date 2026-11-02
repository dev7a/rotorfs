//! One bounded arbitrary-read transaction on an exclusively owned lane/CQ.
//! Each entry owns slot zero of a distinct bank through the final ACK. Every
//! entry copies to its caller output as soon as its receive group verifies,
//! the final group's before the ACK, and is then delivered: its bytes are
//! final. Cache publication and success happen only after this engine
//! returns from a successful final ACK. The request and every ACK are uplink
//! frames. Once the server accepted this transaction, the lane's next batch
//! is sent behind it as its own BATCH, its first receives posted when this
//! transaction's pass retires.
use crate::{
    cache::TLRemoteReaderCacheBankCount,
    client::Client,
    client_read::{ReadContext, ReadState, refused},
    frame::DataHeader,
    parallel,
    protocol::{
        self, ReadBatchEntry, TLRangeDepth, TLRangeMaximumRetries, TLSharePayloadBytes,
        TLShareReadBatchMaximum, TLShareUplinkBatch, TLShareUplinkReadAck, Uplink,
    },
    read_profile::{BatchPhases, elapsed_ns},
};
use std::{
    ffi::c_int,
    ptr, slice,
    sync::atomic::{AtomicBool, Ordering::Relaxed},
    time::Instant,
};

/// A successor is requested once at most this much of the current pass's
/// payload is left to land: three full frames, ~333 us of wire, against the
/// ~120-200 us the server needs to take its BATCH, check it and prepare its
/// first message from cache. A pass of small entries is that short from its
/// first frame, so its successor goes as soon as the server accepted the
/// pass, and the server reads its entries behind the pass's own.
pub(crate) const SUCCESSOR_LEAD_BYTES: usize = 3 * TLSharePayloadBytes as usize;

struct Batch<'a, S> {
    context: &'a ReadContext,
    state: &'a S,
    id: u64,
    entries: &'a [ReadBatchEntry],
    banks: &'a [u32],
    // Caller outputs, one per entry; none while a successor is only started.
    outputs: &'a [*mut u8],
}
impl<'a, S: ReadState> Batch<'a, S> {
    unsafe fn new(
        context: &'a ReadContext,
        state: &'a S,
        id: u64,
        entries: &'a [ReadBatchEntry],
        banks: &'a [u32],
        outputs: &'a [*mut u8],
    ) -> Result<Self, c_int> {
        if id == 0
            || entries.is_empty()
            || entries.len() > TLShareReadBatchMaximum as usize
            || banks.len() != entries.len()
            || (!outputs.is_empty() && outputs.len() != entries.len())
            || outputs.iter().any(|output| output.is_null())
            || context.slab.is_null()
            || context.slab_bytes > isize::MAX as usize
            || (context.slot_bytes as u64)
                < size_of::<protocol::TLShareDataHeader>() as u64 + TLSharePayloadBytes as u64
            || context.maximum_retries as u64 > TLRangeMaximumRetries as u64
        {
            return Err(libc::EINVAL);
        }
        let bank_bytes = context.slot_bytes as usize * TLRangeDepth as usize;
        let mut total = 0;
        for (index, entry) in entries.iter().enumerate() {
            if entry.handle == 0
                || entry.length == 0
                || entry.length as u64 > TLSharePayloadBytes as u64
                || entry.offset > i64::MAX as u64 - entry.length as u64
                || banks[index] as usize >= context.slab_bytes / bank_bytes
                || banks[index] as u64 >= TLRemoteReaderCacheBankCount as u64
                || banks[..index].contains(&banks[index])
            {
                return Err(libc::EINVAL);
            }
            total += entry.length as u64;
        }
        // SAFETY: the retained lane owns control and registered slab for the
        // complete transaction; no reference to DMA storage is constructed.
        // Client checks the control and the batch's total.
        unsafe {
            Client::new(
                &context.control,
                id,
                0,
                0,
                context.slab,
                total as usize,
                TLShareReadBatchMaximum as u64 * TLSharePayloadBytes as u64,
            )
        }?;
        Ok(Self {
            context,
            state,
            id,
            entries,
            banks,
            outputs,
        })
    }
    fn lengths(&self, first: usize, count: usize) -> [u32; TLRangeDepth as usize] {
        let mut lengths = [0; TLRangeDepth as usize];
        for (length, entry) in lengths.iter_mut().zip(&self.entries[first..first + count]) {
            *length = size_of::<protocol::TLShareDataHeader>() as u32 + entry.length;
        }
        lengths
    }
    fn post(&self, first: usize, phases: &mut BatchPhases) -> Result<(), c_int> {
        let started = Instant::now();
        let result = (|| {
            for index in first..(first + TLRangeDepth as usize).min(self.entries.len()) {
                let length =
                    size_of::<protocol::TLShareDataHeader>() as u32 + self.entries[index].length;
                if self
                    .state
                    .post(self.id, index as u64, self.banks[index], 0, &[length])
                    != 0
                {
                    return Err(libc::EIO);
                }
            }
            Ok(())
        })();
        phases.post_ns = phases.post_ns.saturating_add(elapsed_ns(started));
        result
    }
    fn verify(&self, index: usize) -> bool {
        let entry = &self.entries[index];
        let position =
            self.banks[index] as usize * TLRangeDepth as usize * self.context.slot_bytes as usize;
        // SAFETY: successful strict poll retired this exact initialized frame.
        // Constructor validated bank/slot bounds; no consumer can see reserved
        // banks and no CPU borrow overlaps a later rearm of the slot.
        let bytes = unsafe {
            slice::from_raw_parts(
                self.context.slab.add(position),
                size_of::<protocol::TLShareDataHeader>() + entry.length as usize,
            )
        };
        let Some(header) = DataHeader::decode(bytes) else {
            return false;
        };
        header.matches(self.id, index as u64, entry.offset, entry.length as usize)
            && header.intact(&bytes[size_of::<protocol::TLShareDataHeader>()..])
    }
    fn group_bytes(&self, first: usize, end: usize) -> usize {
        self.entries[first..end]
            .iter()
            .map(|entry| entry.length as usize)
            .sum()
    }
    /// The pass's last `frames` frames, those still to land, are within the
    /// successor's lead.
    fn lead(&self, frames: usize) -> bool {
        let n = self.entries.len();
        self.group_bytes(n - frames, n) <= SUCCESSOR_LEAD_BYTES
    }
    /// First entry of first..first+count that fails verification. The group's
    /// entries verify at once: a cold lane thread checks 1 MiB in ~75 µs.
    fn verify_group(&self, first: usize, count: usize) -> Option<usize> {
        let valid: [AtomicBool; TLRangeDepth as usize] = Default::default();
        let bytes = self.group_bytes(first, first + count);
        // SAFETY: each call reads only its own retired frame and stores its
        // own flag; verify() touches no shared mutable state.
        unsafe {
            parallel::apply(count, bytes, |k| {
                valid[k].store(self.verify(first + k), Relaxed)
            })
        };
        (0..count)
            .find(|&k| !valid[k].load(Relaxed))
            .map(|k| first + k)
    }
    /// Entries in first..end have verified in this pass. A retry rearms only
    /// the suffix from its first failure, so none of them is received again.
    fn copy(&self, first: usize, end: usize, phases: &mut BatchPhases) {
        let end = end.min(self.outputs.len());
        if first >= end {
            return;
        }
        let started = Instant::now();
        let copy = |k: usize| {
            let index = first + k;
            let position = self.banks[index] as usize
                * TLRangeDepth as usize
                * self.context.slot_bytes as usize
                + size_of::<protocol::TLShareDataHeader>();
            // SAFETY: verify() accepted this retired frame and its bank stays
            // reserved and unposted through return. The caller lends each output
            // for its entry length, disjoint from registered memory and others.
            unsafe {
                ptr::copy_nonoverlapping(
                    self.context.slab.add(position),
                    self.outputs[index],
                    self.entries[index].length as usize,
                );
            }
        };
        // SAFETY: distinct entries own distinct banks and disjoint outputs.
        unsafe { parallel::apply(end - first, self.group_bytes(first, end), copy) };
        phases.miss_copy_ns = phases.miss_copy_ns.saturating_add(elapsed_ns(started));
    }
    fn submit(&self, phases: &mut BatchPhases) -> Result<(), c_int> {
        self.post(0, phases)?;
        self.send_request(0)
    }
    /// The BATCH. Standalone (`follows` 0), it may ring the doorbell, and is
    /// sent once its first group is posted: the server's answer, data or a
    /// refusal, lands there. As a successor it names the transaction it
    /// follows, which keeps the server awake. No response or Ready follows.
    fn send_request(&self, follows: u64) -> Result<(), c_int> {
        crate::read_trace::record(
            crate::read_trace::REQUEST,
            self.id,
            self.entries.len() as u64,
        );
        let mut frame = batch_frame(self.id, follows, self.entries);
        match self.state.uplink(&mut frame, follows == 0) {
            0 => Ok(()),
            error => Err(error),
        }
    }
    /// Entry zero's frame, once the first group retired: data, or the
    /// server's refusal of the whole batch, which fills that group.
    fn refusal(&self) -> Result<(), c_int> {
        let entry = &self.entries[0];
        let position =
            self.banks[0] as usize * TLRangeDepth as usize * self.context.slot_bytes as usize;
        // SAFETY: the group's strict poll retired this frame and its bank is
        // reserved; only the header is read, never payload.
        let header = unsafe {
            slice::from_raw_parts(
                self.context.slab.add(position),
                size_of::<protocol::TLShareDataHeader>(),
            )
        };
        refused(header, self.id, 0, entry.offset, entry.length)
    }
    /// Waits for one receive group frame by frame. The first pass's first
    /// frame is checked for a refusal, which accepts the transaction; at
    /// each frame that leaves at most SUCCESSOR_LEAD_BYTES of the pass to
    /// land, the successor is offered, unless the pass already failed.
    #[allow(clippy::too_many_arguments)]
    fn receive(
        &self,
        first: usize,
        count: usize,
        left: usize,
        accepted: &mut bool,
        failed: bool,
        receive: &mut crate::verbs::ReceiveProgress,
        phases: &mut BatchPhases,
        successor: &mut dyn Successor,
    ) -> Result<(), c_int> {
        let lengths = self.lengths(first, count);
        for until in 1..=count {
            let started = Instant::now();
            let error = self.state.poll_progress(
                self.id,
                first as u64,
                &lengths[..count],
                receive,
                true,
                until,
                false,
            );
            phases.receive_ns = phases.receive_ns.saturating_add(elapsed_ns(started));
            if error != 0 {
                return Err(libc::EIO);
            }
            if !*accepted {
                // A refusal fills the first group; its frame 0 decides. The
                // rest of the group retires before the refusal is returned,
                // so no completion of it is left behind.
                if let Err(status) = self.refusal() {
                    if self.state.poll_progress(
                        self.id,
                        first as u64,
                        &lengths[..count],
                        receive,
                        true,
                        count,
                        false,
                    ) != 0
                    {
                        return Err(libc::EIO);
                    }
                    return Err(status);
                }
                *accepted = true;
            }
            let remaining = left - until;
            if !failed && remaining > 0 && self.lead(remaining) {
                successor.request(self.id, remaining)?;
            }
        }
        crate::read_trace::record(crate::read_trace::GROUP, self.id, first as u64);
        *receive = crate::verbs::ReceiveProgress::default();
        Ok(())
    }
    fn run(
        &self,
        submitted: bool,
        mut received: usize,
        receive: &mut crate::verbs::ReceiveProgress,
        phases: &mut BatchPhases,
        successor: &mut dyn Successor,
        delivery: &mut dyn Delivery,
    ) -> Result<(), c_int> {
        if !submitted {
            let started = Instant::now();
            let result = self.submit(phases);
            let control_ns = elapsed_ns(started);
            phases.control_ns = phases.control_ns.saturating_add(control_ns);
            crate::read_profile::record_control(control_ns);
            result?;
        }
        let n = self.entries.len();
        // Nothing is sent behind this transaction before the server accepted
        // it: its first frame landed and is no refusal. Early progress
        // checked that once it retired the first group.
        let mut accepted = received > 0;
        let mut sequence = 0;
        let mut retries = 0;
        loop {
            let mut failed = None;
            // Frames of this pass still to land. When early progress already
            // retired some, a promoted successor's own successor may be due
            // at once: with every group retired, its first group is posted
            // before its BATCH is sent.
            let mut left = n - sequence - received;
            if accepted && received > 0 && self.lead(left) {
                successor.request(self.id, left)?;
            }
            let mut first = sequence;
            while first < n {
                let count = (n - first).min(TLRangeDepth as usize);
                if first >= received {
                    self.receive(
                        first,
                        count,
                        left,
                        &mut accepted,
                        failed.is_some(),
                        receive,
                        phases,
                        successor,
                    )?;
                    left -= count;
                    if first + count < n {
                        self.post(first + count, phases)?;
                    } else {
                        // The final group retired: a successor sent during
                        // the pass gets its first receives now, before this
                        // group is verified, so its first frames can follow
                        // this group at once.
                        successor.post_first()?;
                        if failed.is_none() {
                            successor.request(self.id, 0)?;
                        }
                    }
                }
                if failed.is_none() {
                    let started = Instant::now();
                    failed = self.verify_group(first, count);
                    phases.verify_ns = phases.verify_ns.saturating_add(elapsed_ns(started));
                    // The next group is already posted: this copy overlaps its
                    // DMA. The transaction's success is still decided only by
                    // the final ACK, but these entries' bytes are final.
                    let end = failed.unwrap_or(first + count);
                    self.copy(first, end, phases);
                    if first < end {
                        delivery.delivered(first, end);
                    }
                }
                first += count;
            }
            let mut ack = Uplink {
                kind: TLShareUplinkReadAck,
                ack_request: self.id,
                ack_next: n as u64,
                ..Uplink::default()
            };
            if let Some(next) = failed {
                retries += 1;
                if retries > self.context.maximum_retries {
                    return Err(libc::EIO);
                }
                // A successor's first frames follow the failed pass: they land
                // before the retried suffix, which is posted behind them.
                successor.absorb()?;
                // Every receive from the failed window has retired. No bank
                // was published, so any entry suffix can be safely rearmed.
                self.post(next, phases)?;
                // The first attempt (including any early completions) has fully
                // retired before suffix retry. No old seen mask can cross ACK.
                received = 0;
                *receive = crate::verbs::ReceiveProgress::default();
                ack.ack_next = next as u64;
                ack.ack_status = libc::EBADMSG as u32;
            } else {
                // The last offer, for jobs that arrived while the final group
                // was verified and copied.
                successor.request(self.id, 0)?;
            }
            crate::read_trace::record(
                crate::read_trace::ACK,
                self.id,
                ack.ack_next | u64::from(failed.is_some()) << 32,
            );
            let started = Instant::now();
            let error = self.state.uplink(&mut ack, false);
            phases.ack_ns = phases.ack_ns.saturating_add(elapsed_ns(started));
            if error != 0 {
                return Err(libc::EIO);
            }
            match failed {
                Some(next) => sequence = next,
                None => return Ok(()),
            }
        }
    }
}

/// A BATCH frame: its request, and the transaction it follows (0: none).
fn batch_frame(id: u64, follows: u64, entries: &[ReadBatchEntry]) -> Uplink {
    let mut frame = Uplink {
        kind: TLShareUplinkBatch,
        ack_request: follows,
        request: id,
        count: entries.len(),
        ..Uplink::default()
    };
    frame.entries[..entries.len()].copy_from_slice(entries);
    frame
}

/// Caller owns the lane/CQ, distinct reserved banks, and all registered memory
/// through return and terminal retirement after ANY failure, including a partial
/// initial post or a refusal. This function never frees banks.
/// Each `outputs[i]` is lent for `entries[i].length` bytes, disjoint from
/// registered memory and every other output; every entry has one. After a
/// failure an output may hold verified bytes; only the entries `delivery`
/// was told of hold their final bytes.
#[allow(clippy::too_many_arguments)]
pub(crate) unsafe fn read<S: ReadState>(
    context: &ReadContext,
    state: &S,
    id: u64,
    entries: &[ReadBatchEntry],
    banks: &[u32],
    outputs: &[*mut u8],
    phases: &mut BatchPhases,
    successor: &mut dyn Successor,
    delivery: &mut dyn Delivery,
) -> c_int {
    let started = Instant::now();
    phases.requests += 1;
    phases.miss_entries += entries.len() as u64;
    let before_receive = phases.receive_ns;
    let result = (|| {
        // SAFETY: all owners, outputs and DMA storage outlive this synchronous
        // transaction.
        let batch = unsafe { Batch::new(context, state, id, entries, banks, outputs) }?;
        batch.run(
            false,
            0,
            &mut crate::verbs::ReceiveProgress::default(),
            phases,
            successor,
            delivery,
        )
    })();
    phases.engine_ns = phases.engine_ns.saturating_add(elapsed_ns(started));
    crate::read_profile::record_dma_wait(phases.receive_ns - before_receive);
    result.err().unwrap_or(0)
}

/// Owns only immutable transaction identity and bounded accounting. The lane
/// family and reserved banks remain retained by its coordinator work item.
/// Dropping this value never releases receive banks: any failure requires
/// terminal QP retirement.
pub(crate) struct Pending {
    pub(crate) id: u64,
    pub(crate) entries: Vec<ReadBatchEntry>,
    pub(crate) banks: [u32; TLShareReadBatchMaximum as usize],
    pub(crate) phases: BatchPhases,
    // Prefix of fully retired groups, followed by at most one posted partial
    // group. All banks remain reserved; none of these bytes is yet trusted.
    pub(crate) received: usize,
    pub(crate) receive: crate::verbs::ReceiveProgress,
    // Its BATCH is on the wire for the current pass of the transaction it
    // follows (or it was submitted standalone).
    pub(crate) sent: bool,
    // Its first receive group is posted.
    pub(crate) posted: bool,
    // Its first group held the server's refusal (0: none), found by early
    // progress or while the transaction ahead absorbed it. Nothing more was
    // posted; its owner reports it.
    pub(crate) refusal: c_int,
}

/// The entries whose caller outputs hold their final bytes: verified and
/// copied in the current pass. Each entry is delivered once, in order; a
/// retry receives only entries after its failure, so a delivered output is
/// never written again, even when the transaction then fails.
pub(crate) trait Delivery {
    fn delivered(&mut self, first: usize, end: usize);
}
impl Delivery for () {
    fn delivered(&mut self, _: usize, _: usize) {}
}

/// The lane's next transaction, sent while this one is in flight.
pub(crate) trait Successor {
    /// Called by run only once the server accepted the transaction `follows`
    /// and while its pass has not failed, when `remaining` frames of the pass
    /// are still to land: at most SUCCESSOR_LEAD_BYTES of payload, and 0 once
    /// its final group retired. Resends an absorbed successor at its first call;
    /// otherwise may collect one. A BATCH sent with `remaining` 0 has its
    /// first group posted first.
    fn request(&mut self, follows: u64, remaining: usize) -> Result<(), c_int>;
    /// This pass's final group retired: post the first group of a successor
    /// sent during the pass. Called at every final retire, failed pass or not.
    fn post_first(&mut self) -> Result<(), c_int>;
    /// This pass failed: a successor whose first group is posted waits until
    /// that group retired and checks its frame 0. A refusal is recorded
    /// (EACCES also fails this transaction); otherwise the group is discarded
    /// and the successor gets a new request ID, unsent.
    fn absorb(&mut self) -> Result<(), c_int>;
}
impl Successor for () {
    fn request(&mut self, _: u64, _: usize) -> Result<(), c_int> {
        Ok(())
    }
    fn post_first(&mut self) -> Result<(), c_int> {
        Ok(())
    }
    fn absorb(&mut self) -> Result<(), c_int> {
        Ok(())
    }
}

/// Validates one already-admitted batch and sends its BATCH: standalone
/// (`follows` 0) after its first group is posted, or as the successor of the
/// transaction `follows`, posting its first group first only when `post`.
/// Even an error may follow partial posting or sending, so the caller must
/// retain this Pending and all banks until terminal retirement.
unsafe fn start<S: ReadState>(
    context: &ReadContext,
    state: &S,
    pending: &mut Pending,
    follows: u64,
    post: bool,
) -> c_int {
    let started = Instant::now();
    // A resend after an absorb is the same cohort's request.
    if !pending.sent && pending.phases.requests == 0 {
        pending.phases.requests = 1;
        pending.phases.miss_entries = pending.entries.len() as u64;
    }
    // SAFETY: caller exclusively owns this lane and every reserved bank.
    let result = unsafe {
        Batch::new(
            context,
            state,
            pending.id,
            &pending.entries,
            &pending.banks[..pending.entries.len()],
            &[],
        )
    }
    .and_then(|batch| {
        if post {
            pending.posted = true;
            if follows != 0 {
                crate::read_trace::record(crate::read_trace::FIRST, pending.id, 0);
            }
            batch.post(0, &mut pending.phases)?;
        }
        pending.sent = true;
        batch.send_request(follows)
    });
    let elapsed = elapsed_ns(started);
    pending.phases.engine_ns += elapsed;
    pending.phases.control_ns += elapsed;
    crate::read_profile::record_control(elapsed);
    result.err().unwrap_or(0)
}

/// Starts a batch after the previous transaction's final ACK: its first
/// receives are posted before its standalone BATCH is sent.
pub(crate) unsafe fn submit<S: ReadState>(
    context: &ReadContext,
    state: &S,
    pending: &mut Pending,
) -> c_int {
    // SAFETY: forwards the caller's exclusive lane and bank ownership.
    unsafe { start(context, state, pending, 0, true) }
}

/// Sends a successor's BATCH behind the transaction `follows`, which the
/// server accepted. Its first receives are posted first when `remaining` is
/// 0 (that transaction's pass retired), and otherwise by post_first() at the
/// pass's final retire, so the receive queue keeps wire order.
pub(crate) unsafe fn request<S: ReadState>(
    context: &ReadContext,
    state: &S,
    pending: &mut Pending,
    follows: u64,
    remaining: usize,
) -> c_int {
    if pending.sent || follows == 0 {
        return libc::EINVAL;
    }
    // SAFETY: forwards the caller's exclusive lane and bank ownership.
    unsafe { start(context, state, pending, follows, remaining == 0) }
}

/// Posts a sent successor's first receive group at the final retire of the
/// pass it was sent in: every receive of that pass retired, so the receive
/// queue keeps wire order.
pub(crate) unsafe fn post_first<S: ReadState>(
    context: &ReadContext,
    state: &S,
    pending: &mut Pending,
) -> c_int {
    if !pending.sent || pending.posted {
        return libc::EINVAL;
    }
    let started = Instant::now();
    // SAFETY: caller exclusively owns this lane and every reserved bank.
    let result = unsafe {
        Batch::new(
            context,
            state,
            pending.id,
            &pending.entries,
            &pending.banks[..pending.entries.len()],
            &[],
        )
    }
    .and_then(|batch| {
        pending.posted = true;
        crate::read_trace::record(crate::read_trace::FIRST, pending.id, 0);
        batch.post(0, &mut pending.phases)
    });
    pending.phases.engine_ns += elapsed_ns(started);
    result.err().unwrap_or(0)
}

/// The pass ahead failed after this successor's first group was posted: its
/// frames land in those receives before the retried suffix. Waits for them,
/// then checks frame 0 and discards the rest. A refusal is recorded for the
/// successor's own owner, and also fails the transaction ahead when read
/// admission was revoked (EACCES) or the frame is malformed (EPROTO).
/// Otherwise the successor becomes unsent under `fresh()`'s request ID,
/// which exceeds every ID the server saw; its banks are posted again only
/// when it is resent.
pub(crate) unsafe fn absorb<S: ReadState>(
    context: &ReadContext,
    state: &S,
    pending: &mut Pending,
    fresh: impl FnOnce() -> u64,
) -> c_int {
    if !pending.posted || pending.refusal != 0 {
        return 0;
    }
    let started = Instant::now();
    let result = (|| {
        // SAFETY: caller exclusively owns this lane and every reserved bank.
        let batch = unsafe {
            Batch::new(
                context,
                state,
                pending.id,
                &pending.entries,
                &pending.banks[..pending.entries.len()],
                &[],
            )
        }?;
        let count = pending.entries.len().min(TLRangeDepth as usize);
        let lengths = batch.lengths(0, count);
        let poll_started = Instant::now();
        let code = state.poll_progress(
            pending.id,
            0,
            &lengths[..count],
            &mut pending.receive,
            true,
            count,
            false,
        );
        pending.phases.receive_ns += elapsed_ns(poll_started);
        if code != 0 {
            return Err(libc::EIO);
        }
        Ok(batch.refusal())
    })();
    pending.phases.engine_ns += elapsed_ns(started);
    match result {
        Err(error) => error,
        Ok(Ok(())) => {
            pending.id = fresh();
            pending.received = 0;
            pending.receive = crate::verbs::ReceiveProgress::default();
            pending.sent = false;
            pending.posted = false;
            0
        }
        Ok(Err(status)) => {
            pending.refusal = status;
            if status == libc::EACCES || status == libc::EPROTO {
                status
            } else {
                0
            }
        }
    }
}

/// Advances only currently available successor completions. One old-copy
/// boundary causes at most one actual CQ poll and one depth-three repost. No
/// payload access, CRC, ACK or publication occurs on this path; the first
/// group's header is read for a refusal, which is recorded for the owner.
pub(crate) unsafe fn progress<S: ReadState>(
    context: &ReadContext,
    state: &S,
    pending: &mut Pending,
) -> c_int {
    if !pending.posted {
        return libc::EINVAL;
    }
    if pending.received == pending.entries.len() || pending.refusal != 0 {
        return 0;
    }
    let started = Instant::now();
    pending.phases.early_polls += 1;
    let result = (|| {
        // SAFETY: current owner retains the successor's complete admitted state.
        let batch = unsafe {
            Batch::new(
                context,
                state,
                pending.id,
                &pending.entries,
                &pending.banks[..pending.entries.len()],
                &[],
            )
        }?;
        let first = pending.received;
        let count = (pending.entries.len() - first).min(TLRangeDepth as usize);
        let lengths = batch.lengths(first, count);
        let poll_started = Instant::now();
        let code = state.poll_progress(
            pending.id,
            first as u64,
            &lengths[..count],
            &mut pending.receive,
            false,
            count,
            false,
        );
        pending.phases.receive_ns += elapsed_ns(poll_started);
        if code != 0 {
            return Err(code);
        }
        if pending.receive.completed == count {
            pending.received += count;
            pending.receive = crate::verbs::ReceiveProgress::default();
            pending.phases.early_retired_groups += 1;
            if first == 0
                && let Err(status) = batch.refusal()
            {
                // The successor's own requests fail with it, not this owner's.
                pending.refusal = status;
                return Ok(());
            }
            if pending.received < pending.entries.len() {
                batch.post(pending.received, &mut pending.phases)?;
            }
        }
        Ok(())
    })();
    let elapsed = elapsed_ns(started);
    pending.phases.early_ns += elapsed;
    pending.phases.engine_ns += elapsed;
    result.err().unwrap_or(0)
}

/// Resumes the sole lane/CQ owner on its independent executor. No transport or
/// monitor reference survives the submit/finish handoff. Outputs and
/// deliveries follow read(): early-retired groups copy, and are delivered,
/// only after their verification in this call.
pub(crate) unsafe fn finish<S: ReadState>(
    context: &ReadContext,
    state: &S,
    pending: &mut Pending,
    outputs: &[*mut u8],
    successor: &mut dyn Successor,
    delivery: &mut dyn Delivery,
) -> c_int {
    if !pending.posted {
        return libc::EINVAL;
    }
    let started = Instant::now();
    let result = if pending.refusal != 0 {
        Err(pending.refusal)
    } else {
        // SAFETY: the coordinator retained control, slab, banks and every
        // output across handoff.
        unsafe {
            Batch::new(
                context,
                state,
                pending.id,
                &pending.entries,
                &pending.banks[..pending.entries.len()],
                outputs,
            )
        }
        .and_then(|batch| {
            batch.run(
                true,
                pending.received,
                &mut pending.receive,
                &mut pending.phases,
                successor,
                delivery,
            )
        })
    };
    pending.phases.engine_ns += elapsed_ns(started);
    // Early polling was accumulated locally; publish its time exactly once
    // with the resumed transaction, including a refused one.
    crate::read_profile::record_dma_wait(pending.phases.receive_ns);
    result.err().unwrap_or(0)
}

#[cfg(test)]
#[path = "client_read_batch_tests.rs"]
mod tests;
