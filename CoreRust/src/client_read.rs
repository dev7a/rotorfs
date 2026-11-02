//! Complete client RDMA reads. Request framing, batch verification, retry
//! windows and ACK decisions remain together. Rust owns cache publication and
//! bank reuse; the reader calls the Rust verbs engine and native SDK effects.
//! Every request and acknowledgement is an uplink frame; no transaction
//! waits on the control channel.
use crate::{
    cache::TLRemoteReaderRangeBankCount,
    client::{Client, ClientContext},
    frame::DataHeader,
    protocol::{self, Uplink},
    protocol::{
        TLRangeDepth, TLRangeMaximumRetries, TLRangePayloadBytes, TLRangeSlotBytes,
        TLRangeWindowMessages, TLShareDataMagic, TLShareDepth, TLSharePayloadBytes,
        TLShareProtocolVersion, TLShareRefusalMagic, TLShareSlotBytes, TLShareUplinkRead,
        TLShareUplinkReadAck,
    },
};
use std::{ffi::c_int, slice, time::Instant};

// Reads use the TLRange slot, depth and payload names; the share protocol's
// values are the same.
const _: () = assert!(TLRangeSlotBytes == TLShareSlotBytes);
const _: () = assert!(TLRangeDepth == TLShareDepth && TLRangePayloadBytes == TLSharePayloadBytes);

pub(crate) struct ReadContext {
    pub(crate) control: ClientContext,
    pub(crate) slab: *mut u8,
    pub(crate) slab_bytes: usize,
    pub(crate) slot_bytes: u32,
    pub(crate) maximum_retries: u32,
}
// Internal read ownership contract. The reader uses the same worker condition
// for banks; it never crosses a native forwarder. The admitted owner retains
// registered storage through every posted DMA and supplies successful polls
// only after the whole batch is initialized/retired. An uplink frame is copied
// into the lane's send frame; no provider retains the caller's value.
pub(crate) trait ReadState {
    // Before a stream's first post on its idle lane: zero, or ENOTCONN once
    // the lane is fenced (verbs::ready).
    fn ready(&self) -> c_int;
    // Receives for frames `sequence..` at `lengths`, into `bank`'s slots from
    // `slot`. Exact receive sizes come from the admitted request, never from a
    // received header.
    fn post(&self, id: u64, sequence: u64, bank: u32, slot: u32, lengths: &[u32]) -> c_int;
    // The caller owns this partial-WC state across copy boundaries and
    // executor handoff. wait=false performs at most one native CQ poll; a
    // waiting poll returns once the group's first `until` receives retired.
    // `slack`: receives are posted behind those, so the wait may see them
    // late (verbs::poll_receive_progress). Successful polling validates all
    // completions before payload access.
    #[allow(clippy::too_many_arguments)]
    fn poll_progress(
        &self,
        id: u64,
        sequence: u64,
        lengths: &[u32],
        progress: &mut crate::verbs::ReceiveProgress,
        wait: bool,
        until: usize,
        slack: bool,
    ) -> c_int;
    // Seals and sends one uplink frame, waiting for its SEND completion.
    // `starts` marks a frame that starts a server step (BATCH or READ): it
    // may ring the doorbell first. Nothing it sends expects a TLS reply.
    fn uplink(&self, frame: &mut Uplink, starts: bool) -> c_int;
    fn publish(&self, bank: u32, offset: u64, length: u32) -> bool;
    fn discard(&self, bank: u32);
    fn rearm(&self, banks: &[u32]) -> bool;
}
struct Read<'a, C> {
    cache: &'a C,
    c: &'a ReadContext,
    banks: &'a [u32],
    id: u64,
    offset: u64,
    length: usize,
    messages: u64,
}
impl<'a, C: ReadState> Read<'a, C> {
    /// # Safety
    /// `c`'s control and slab belong to the reader and stay alive through the
    /// transaction; `ReadState` states completion and bank ownership.
    unsafe fn new(
        c: &'a ReadContext,
        cache: &'a C,
        id: u64,
        handle: u64,
        offset: u64,
        length: usize,
        banks: &'a [u32],
    ) -> Result<Self, c_int> {
        let maximum =
            TLRemoteReaderRangeBankCount as u64 * TLRangeDepth as u64 * TLRangePayloadBytes as u64;
        if c.slab.is_null()
            || length == 0
            || length as u64 > maximum
            || c.slab_bytes > isize::MAX as usize
            || (c.slot_bytes as u64)
                < size_of::<protocol::TLShareDataHeader>() as u64 + TLRangePayloadBytes as u64
            || c.maximum_retries as u64 > TLRangeMaximumRetries as u64
        {
            return Err(libc::EINVAL);
        }
        let messages = (length as u64).div_ceil(TLRangePayloadBytes as u64);
        if banks.len() as u64 != messages.div_ceil(TLRangeDepth as u64) {
            return Err(libc::EINVAL);
        }
        let bank_bytes = c.slot_bytes as usize * TLRangeDepth as usize;
        for (i, bank) in banks.iter().enumerate() {
            if *bank as usize >= c.slab_bytes / bank_bytes || banks[..i].contains(bank) {
                return Err(libc::EINVAL);
            }
        }
        // SAFETY: control and slab stay live; Client checks the control and
        // the range's signed file-offset bound, and does not construct a
        // reference to this slab.
        unsafe { Client::new(&c.control, id, handle, offset, c.slab, length, maximum) }?;
        Ok(Self {
            cache,
            c,
            banks,
            id,
            offset,
            length,
            messages,
        })
    }
    fn bank(&self, sequence: u64) -> u32 {
        self.banks[(sequence / TLRangeDepth as u64) as usize]
    }
    fn lengths(&self, first: u64, count: u32) -> [u32; TLRangeDepth as usize] {
        let mut lengths = [self.c.slot_bytes; TLRangeDepth as usize];
        for (index, length) in lengths[..count as usize].iter_mut().enumerate() {
            let relative = (first + index as u64) * TLRangePayloadBytes as u64;
            *length = (size_of::<protocol::TLShareDataHeader>() as u64
                + (self.length as u64 - relative).min(TLRangePayloadBytes as u64))
                as u32;
        }
        lengths
    }
    /// Posts receives for messages sequence..sequence+count, into their
    /// bank's slots: message m is slot m % TLRangeDepth of bank(m), since
    /// every window, and so every group, starts at a multiple of the depth.
    fn post(&self, sequence: u64, count: u32) -> Result<(), c_int> {
        let lengths = self.lengths(sequence, count);
        // SAFETY: this request exclusively owns the bank and no CPU reference
        // to its slots is live. Receive SGEs match the admitted frame lengths;
        // registered slot capacity and addresses remain unchanged.
        if self.cache.post(
            self.id,
            sequence,
            self.bank(sequence),
            (sequence % TLRangeDepth as u64) as u32,
            &lengths[..count as usize],
        ) == 0
        {
            Ok(())
        } else {
            Err(libc::EIO)
        }
    }
    fn verify(&self, first: u64, count: u32) -> Option<u32> {
        let bank = self.bank(first) as usize;
        let mut total = 0;
        for index in 0..count {
            let sequence = first + index as u64;
            let relative = sequence * TLRangePayloadBytes as u64;
            let length = (self.length as u64 - relative).min(TLRangePayloadBytes as u64) as usize;
            let position =
                (bank * TLRangeDepth as usize + index as usize) * self.c.slot_bytes as usize;
            // SAFETY: successful poll completed and initialized this batch.
            // The bank bounds and slot size were checked at entry. No DMA or
            // cache consumer can write it; this temporary slice is gone before
            // publication, rearming, or another completion callback.
            let bytes = unsafe {
                slice::from_raw_parts(
                    self.c.slab.add(position),
                    size_of::<protocol::TLShareDataHeader>() + length,
                )
            };
            let header = DataHeader::decode(bytes)?;
            if header.magic as u64 != TLShareDataMagic as u64
                || header.version as u64 != TLShareProtocolVersion as u64
                || header.request_id != self.id
                || header.sequence != sequence
                || header.offset != self.offset + relative
                || header.length as usize != length
                || !header.intact(&bytes[size_of::<protocol::TLShareDataHeader>()..])
            {
                return None;
            }
            total += length as u32;
        }
        Some(total)
    }
    fn start(&self, handle: u64) -> Result<(), c_int> {
        // The lane may have been idle since its link went down: a fenced lane
        // starts nothing. Only the fence can tell: a poll of an idle lane
        // finds nothing even after the kernel marked its queue pair.
        if self.cache.ready() != 0 {
            return Err(libc::EIO);
        }
        self.post(0, self.messages.min(TLRangeDepth as u64) as u32)?;
        // The first group is posted before the READ: the server's answer,
        // data or a refusal, lands there. No response or Ready follows.
        let mut frame = Uplink {
            kind: TLShareUplinkRead,
            request: self.id,
            handle,
            offset: self.offset,
            length: self.length as u64,
            ..Uplink::default()
        };
        match self.cache.uplink(&mut frame, true) {
            0 => Ok(()),
            error => Err(error),
        }
    }
    /// A share READ's first frame is data or the server's refusal, which
    /// fills the whole first group. Checked before anything more is posted.
    fn refusal(&self) -> Result<(), c_int> {
        let position = self.bank(0) as usize * TLRangeDepth as usize * self.c.slot_bytes as usize;
        // SAFETY: the successful poll retired this frame; bank bounds and slot
        // size were checked at entry, and only its header is read.
        let header = unsafe {
            slice::from_raw_parts(
                self.c.slab.add(position),
                size_of::<protocol::TLShareDataHeader>(),
            )
        };
        let length = self.length.min(TLRangePayloadBytes as usize) as u32;
        refused(header, self.id, 0, self.offset, length)
    }
    /// Waits for the group of messages first..first+count of the window
    /// ending at `end`, frame by frame. As each frame lands, the message a
    /// group behind it in the window gets its receive, so the server's
    /// SENDs never wait for this client between groups. Every frame but the
    /// window's last has receives posted behind it: the wait may see it late
    /// with the link still busy. The first pass's first frame is checked for
    /// a refusal, which fills the group; the rest of the group retires
    /// before the refusal is returned.
    fn receive(
        &self,
        first: u64,
        count: u32,
        end: u64,
        retries: u32,
        progress: &mut crate::verbs::ReceiveProgress,
        dma_wait_ns: &mut u64,
    ) -> Result<(), c_int> {
        let lengths = self.lengths(first, count);
        let lengths = &lengths[..count as usize];
        // The group's frames land after the previous group's.
        *progress = progress.following();
        for until in 1..=count as usize {
            let frame = first + until as u64 - 1;
            // SAFETY: the adapter waits for these posted receives, checking
            // SDK completions and cancellation inside the Rust verbs module.
            let started = Instant::now();
            let error = self.cache.poll_progress(
                self.id,
                first,
                lengths,
                progress,
                true,
                until,
                frame + 1 < end,
            );
            *dma_wait_ns = dma_wait_ns.saturating_add(crate::read_profile::elapsed_ns(started));
            if error != 0 {
                return Err(libc::EIO);
            }
            if frame == 0
                && retries == 0
                && let Err(status) = self.refusal()
            {
                if self.cache.poll_progress(
                    self.id,
                    first,
                    lengths,
                    progress,
                    true,
                    count as usize,
                    false,
                ) != 0
                {
                    return Err(libc::EIO);
                }
                return Err(status);
            }
            if frame + (TLRangeDepth as u64) < end {
                self.post(frame + TLRangeDepth as u64, 1)?;
            }
        }
        Ok(())
    }
    fn run(&self, handle: u64, dma_wait_ns: &mut u64) -> Result<(), c_int> {
        let started = Instant::now();
        let result = self.start(handle);
        crate::read_profile::record_control(crate::read_profile::elapsed_ns(started));
        result?;
        let mut sequence = 0;
        let mut retries = 0;
        let mut progress = crate::verbs::ReceiveProgress::default();
        while sequence < self.messages {
            let end = (sequence + TLRangeWindowMessages as u64).min(self.messages);
            let mut retry = None;
            let mut first = sequence;
            while first < end {
                let count = (end - first).min(TLRangeDepth as u64) as u32;
                self.receive(first, count, end, retries, &mut progress, dma_wait_ns)?;
                let bytes = if retry.is_none() {
                    self.verify(first, count)
                } else {
                    None
                };
                if let Some(bytes) = bytes {
                    // Verification borrows ended; the Rust cache publishes
                    // initialized storage under the existing worker condition.
                    if !self.cache.publish(
                        self.bank(first),
                        self.offset + first * TLRangePayloadBytes as u64,
                        bytes,
                    ) {
                        return Err(libc::ECANCELED);
                    }
                } else {
                    retry.get_or_insert(first);
                    self.cache.discard(self.bank(first));
                }
                first += count as u64;
            }
            let next = retry.unwrap_or(end);
            if retry.is_some() {
                retries += 1;
                if retries > self.c.maximum_retries {
                    return Err(libc::EIO);
                }
            } else {
                retries = 0;
            }
            if next < self.messages {
                let count = (self.messages - next).min(TLRangeWindowMessages as u64);
                let start = (next / TLRangeDepth as u64) as usize;
                let banks =
                    &self.banks[start..start + count.div_ceil(TLRangeDepth as u64) as usize];
                // Only unpublished, request-owned banks are reusable.
                if !self.cache.rearm(banks) {
                    return Err(libc::EIO);
                }
                self.post(next, count.min(TLRangeDepth as u64) as u32)?;
            }
            let mut frame = Uplink {
                kind: TLShareUplinkReadAck,
                ack_request: self.id,
                ack_next: next,
                ack_status: if retry.is_some() {
                    libc::EBADMSG as u32
                } else {
                    0
                },
                ..Uplink::default()
            };
            if self.cache.uplink(&mut frame, false) != 0 {
                return Err(libc::EIO);
            }
            sequence = next;
        }
        Ok(())
    }
}
/// A retired first frame's verdict: a data frame passes, the server's refusal
/// of this request returns its errno, and any other refusal is a protocol
/// error. `header` is the frame's first ReadDataHeaderBytes.
pub(crate) fn refused(
    header: &[u8],
    id: u64,
    sequence: u64,
    offset: u64,
    length: u32,
) -> Result<(), c_int> {
    if u32::from_be_bytes(header[0..4].try_into().unwrap()) as u64 != TLShareRefusalMagic as u64 {
        return Ok(());
    }
    Err(
        protocol::refusal(header, id, sequence, offset, length, crate::crc::checksum)
            .unwrap_or(libc::EPROTO),
    )
}
/// Caller retains context, native adapters, slab and distinct reserved banks.
/// Poll success retires DMA before verification; cache publication ends that
/// request's exclusive access. Failure leaves teardown/retirement to the owner.
pub(crate) unsafe fn read<C: ReadState>(
    context: &ReadContext,
    cache: &C,
    id: u64,
    handle: u64,
    offset: u64,
    length: usize,
    banks: &[u32],
) -> c_int {
    // SAFETY: caller lends each record/bank/slab for the complete transaction.
    match unsafe { Read::new(context, cache, id, handle, offset, length, banks) } {
        Ok(read) => {
            let mut dma_wait_ns = 0;
            let result = read.run(handle, &mut dma_wait_ns);
            crate::read_profile::record_dma_wait(dma_wait_ns);
            result.err().unwrap_or(0)
        }
        Err(error) => error,
    }
}

#[cfg(test)]
#[path = "client_read_tests.rs"]
mod tests;
