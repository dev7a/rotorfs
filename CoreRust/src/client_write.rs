//! Complete client RDMA writes: a WRITE uplink frame, then the table of the
//! file ranges and their data behind it, and the server's answers in the
//! downlink receive. Each message goes at exactly its header and payload.
//! Borrowed registered slots are never referenced by Rust while a SEND may
//! still read them. The reader owns DMA retirement; native callbacks provide
//! SDK posting/completion records only.
use crate::{
    client::{Client, ClientContext, ClientResult, finish, result},
    frame::DataHeader,
    protocol::{self, Downlink, Uplink},
    protocol::{
        TLShareControlFrameBytes, TLShareDepth, TLShareDownlinkFinal, TLShareDownlinkRefused,
        TLShareDownlinkWindowAck, TLShareMaximumRetries, TLShareMaximumWriteBytes,
        TLSharePayloadBytes, TLShareUplinkWrite, TLShareWindowMessages, TLShareWriteSendSlots,
        WriteExtent,
    },
    response::Response,
};
use std::{ffi::c_int, ptr, slice};

/// A segment of a write: bytes the caller keeps unchanged through the call.
/// RotorFSReaderWrite takes an array of them.
#[repr(C)]
pub struct Segment {
    pub(crate) bytes: *const u8,
    pub(crate) length: usize,
}
const _: () = assert!(size_of::<Segment>() == 16 && align_of::<Segment>() == 8);
const _: () = assert!(
    std::mem::offset_of!(Segment, bytes) == 0 && std::mem::offset_of!(Segment, length) == 8
);

pub(crate) struct WriteContext<'a> {
    pub(crate) control: ClientContext,
    pub(crate) transport: crate::verbs::Context,
    /// The lane's uplink, and the source of a doorbell's request ID.
    pub(crate) uplink: &'a crate::uplink::Lane,
    pub(crate) doorbell: &'a dyn Fn() -> u64,
    pub(crate) maximum_retries: u32,
}
struct Write<'a> {
    c: &'a WriteContext<'a>,
    /// The file ranges, whose data the segments hold back to back.
    extents: &'a [WriteExtent],
    segments: &'a [Segment],
    id: u64,
    handle: u64,
    length: usize,
    cursor: usize,
    start: usize,
}
impl<'a> Write<'a> {
    /// # Safety
    /// Registered ring and immutable source segments are live and disjoint
    /// through return. Only the admitted producer uses these completion queues.
    unsafe fn new(
        c: *const WriteContext<'a>,
        id: u64,
        handle: u64,
        extents: &'a [WriteExtent],
        segments: *const Segment,
        count: usize,
        length: usize,
    ) -> Result<Self, c_int> {
        // SAFETY: caller supplies an aligned live record or null.
        let c = unsafe { c.as_ref() }.ok_or(libc::EINVAL)?;
        if c.transport.slab.is_null()
            || c.transport.native.is_null()
            || c.transport.data > c.transport.slab_bytes
            || c.transport.slab_bytes > isize::MAX as usize
            || (c.transport.slot as u64)
                < size_of::<protocol::TLShareDataHeader>() as u64 + TLSharePayloadBytes as u64
            || c.transport.data < c.transport.slot as usize * TLShareWriteSendSlots as usize
            || c.maximum_retries == 0
            || c.maximum_retries as u64 > TLShareMaximumRetries as u64
            || count > isize::MAX as usize / size_of::<Segment>()
            || (count != 0 && segments.is_null())
            || (length != 0 && !protocol::write_extents_valid(extents, length as u64))
            || (length == 0 && !extents.is_empty())
        {
            return Err(libc::EINVAL);
        }
        // SAFETY: context and native control are live for this complete call.
        // Client checks the control and the length; the ranges carry the
        // file offsets.
        unsafe {
            Client::new(
                &c.control,
                id,
                handle,
                0,
                c.transport.slab,
                length,
                TLShareMaximumWriteBytes as u64,
            )
        }?;
        let segments = if count == 0 {
            &[]
        } else {
            // SAFETY: caller supplies exactly count immutable segment records.
            unsafe { slice::from_raw_parts(segments, count) }
        };
        let mut total = 0usize;
        for segment in segments {
            if segment.length > length - total || (segment.length != 0 && segment.bytes.is_null()) {
                return Err(libc::EINVAL);
            }
            total += segment.length;
        }
        if total != length {
            return Err(libc::EINVAL);
        }
        Ok(Self {
            c,
            extents,
            segments,
            id,
            handle,
            length,
            cursor: 0,
            start: 0,
        })
    }
    /// Prepares message `sequence` in idle send slot `slot`: the table for
    /// message 0, a payload of data after it. Returns its length on the wire.
    fn prepare(&mut self, sequence: u64, slot: u32) -> u32 {
        let length = protocol::write_payload(sequence, self.extents.len(), self.length as u64);
        // SAFETY: slot is inside the validated registered ring and idle. Native
        // completion semantics ensure the prior SEND of this slot has retired.
        let message = unsafe {
            self.c
                .transport
                .slab
                .add(slot as usize * self.c.transport.slot as usize)
        };
        // SAFETY: full header and payload fit within the validated slot size.
        let destination = unsafe { message.add(size_of::<protocol::TLShareDataHeader>()) };
        if sequence == 0 {
            // SAFETY: the table fits a payload (protocol.rs) and the idle slot
            // is disjoint from the borrowed ranges; no slice survives the call.
            let table = unsafe { slice::from_raw_parts_mut(destination, length) };
            protocol::encode_write_extents(self.extents, table);
        } else {
            self.copy(
                protocol::write_data_offset(sequence) as usize,
                destination,
                length,
            );
        }
        // SAFETY: the table or copy initialized the whole payload; the slot is
        // still idle.
        let payload = unsafe { slice::from_raw_parts(destination, length) };
        let mut header = [0; size_of::<protocol::TLShareDataHeader>()];
        let mut data = DataHeader::new(
            self.id,
            sequence,
            protocol::write_data_offset(sequence),
            length as u32,
        );
        // Message 0 is the write's table, which places every byte after it:
        // its payload is always checked.
        if sequence == 0 {
            data = data.checked();
        }
        data.sealed(payload).encode(&mut header);
        // SAFETY: header fits the idle slot; stack source is disjoint. No Rust
        // reference to the slot or payload survives this function before posting.
        unsafe {
            ptr::copy_nonoverlapping(header.as_ptr(), message, header.len());
        }
        (header.len() + length) as u32
    }
    /// Copies `length` data bytes from data offset `relative` to `destination`.
    fn copy(&mut self, relative: usize, destination: *mut u8, length: usize) {
        while self.cursor > 0 && self.start > relative {
            self.cursor -= 1;
            self.start -= self.segments[self.cursor].length;
        }
        while self.start + self.segments[self.cursor].length <= relative {
            self.start += self.segments[self.cursor].length;
            self.cursor += 1;
        }
        let mut copied = 0;
        while copied < length {
            let segment = &self.segments[self.cursor];
            if segment.length == 0 {
                self.cursor += 1;
                continue;
            }
            let within = relative + copied - self.start;
            let n = (length - copied).min(segment.length - within);
            // SAFETY: validated immutable source segments cover the request and
            // are disjoint from this idle destination. No slice covers DMA slots.
            unsafe {
                ptr::copy_nonoverlapping(segment.bytes.add(within), destination.add(copied), n);
            }
            copied += n;
            if copied < length {
                self.start += segment.length;
                self.cursor += 1;
            }
        }
    }
    fn post(&self, slot: u32, sequence: u64, length: u32) -> Result<(), c_int> {
        // SAFETY: a fully prepared idle slot is submitted; native owner retains
        // registration until completion, including on every error path.
        if unsafe { crate::verbs::post_send(&self.c.transport, slot, self.id, sequence, length) }
            == 0
        {
            Ok(())
        } else {
            Err(libc::EIO)
        }
    }
    fn poll(&self, limit: u32) -> Result<u32, c_int> {
        // SAFETY: blocking native poll observes SEND completions, never mutates
        // borrowed Rust memory, and retires the oldest in-flight sends in order.
        let n = unsafe { crate::verbs::poll_send(&self.c.transport, limit) };
        if n <= 0 || n as u32 > limit {
            Err(libc::EIO)
        } else {
            Ok(n as u32)
        }
    }
    fn partial(&self, response: Response, result: &mut ClientResult) -> Result<(), c_int> {
        if response.transferred() > self.length as u64 {
            return Err(libc::EPROTO);
        }
        let status = response.status();
        result.response = response.0;
        result.has_partial = true;
        if status == libc::EBADMSG || status == libc::EPROTO {
            return Err(status);
        }
        result.error = status;
        Ok(())
    }
    /// Sends the WRITE frame and waits for its completion, so the send CQ
    /// then holds only data SENDs, which it counts without work IDs.
    fn request(&self) -> Result<(), c_int> {
        let mut frame = Uplink {
            kind: TLShareUplinkWrite,
            request: self.id,
            handle: self.handle,
            count: self.extents.len(),
            length: self.length as u64,
            ..Uplink::default()
        };
        // SAFETY: this write owns the lane's CQs; the context binds its control.
        match unsafe {
            crate::uplink::send(
                self.c.uplink,
                &self.c.transport,
                &mut frame,
                true,
                self.c.doorbell,
            )
        } {
            0 => Ok(()),
            error => Err(error),
        }
    }
    fn post_downlink(&self) -> Result<(), c_int> {
        // SAFETY: R is idle and disjoint from the data slots; it stays
        // registered on error until the reader retires the QP.
        match unsafe { crate::verbs::post_downlink(&self.c.transport) } {
            0 => Ok(()),
            error => Err(error),
        }
    }
    /// The server's next answer: a checked downlink frame for this write.
    fn downlink(&self) -> Result<Downlink, c_int> {
        let mut frame = [0; TLShareControlFrameBytes as usize];
        // SAFETY: native completions end R's DMA before the copy into this
        // stack frame; no pointer is retained.
        match unsafe { crate::verbs::poll_downlink(&self.c.transport, &mut frame) } {
            0 => protocol::downlink(&frame, self.id, crate::crc::checksum).ok_or(libc::EPROTO),
            error => Err(error),
        }
    }
    /// Streams messages [first, end) with at most TLShareDepth in flight,
    /// preparing the next into the other half of the two-batch send ring.
    fn stream(&mut self, first: u64, end: u64) -> Result<(), c_int> {
        let mut next = first;
        let mut in_flight = 0;
        while next < end || in_flight > 0 {
            while next < end && in_flight < TLShareDepth as u32 {
                let slot = (next % TLShareWriteSendSlots as u64) as u32;
                let length = self.prepare(next, slot);
                // SAFETY: the retained context's clock; nothing is borrowed.
                unsafe { crate::uplink::stamp(self.c.uplink, &self.c.transport) };
                self.post(slot, next, length)?;
                next += 1;
                in_flight += 1;
            }
            in_flight -= self.poll(in_flight)?;
        }
        Ok(())
    }
    #[allow(non_upper_case_globals)]
    fn run(&mut self, result: &mut ClientResult) -> Result<(), c_int> {
        const WINDOW_ACK: u64 = TLShareDownlinkWindowAck as u64;
        const FINAL: u64 = TLShareDownlinkFinal as u64;
        let messages = protocol::write_messages(self.length as u64);
        let first_window = messages.min(TLShareWindowMessages as u64);
        let (mut start, mut end, mut retries) = (0, first_window, 0);
        // R is posted before anything the server answers.
        self.post_downlink()?;
        self.request()?;
        loop {
            // The data follows the WRITE at once: Thunderbolt holds each SEND
            // until the server, having admitted the write, posts its receive.
            self.stream(start, end)?;
            let answer = self.downlink()?;
            let response = Response(answer.response);
            let status = answer.status as c_int;
            match answer.kind as u64 {
                WINDOW_ACK if status == 0 && answer.next == end && end < messages => {
                    start = end;
                    end = (end + TLShareWindowMessages as u64).min(messages);
                    retries = 0;
                }
                WINDOW_ACK
                    if status == libc::EBADMSG
                        && (start..end).contains(&answer.next)
                        && retries < self.c.maximum_retries =>
                {
                    retries += 1;
                    start = answer.next;
                }
                // A refusal comes after the first window, which the server
                // drained without writing: the lane goes on.
                FINAL if answer.flags as u64 == TLShareDownlinkRefused as u64 => {
                    if start != 0 || end != first_window || retries != 0 {
                        return Err(libc::EPROTO);
                    }
                    result.error = status;
                    result.refused_before_data = true;
                    return Ok(());
                }
                FINAL if response.handle() != self.handle => {
                    return Err(libc::EPROTO);
                }
                FINAL if status != 0 => return self.partial(response, result),
                FINAL if end == messages && response.transferred() == self.length as u64 => {
                    result.response = response.0;
                    return Ok(());
                }
                _ => return Err(libc::EPROTO),
            }
            self.post_downlink()?;
        }
    }
}
/// Writes `length` bytes, the concatenation of `count` segments, into the
/// file ranges `extents` of `handle`, which they fill in order.
///
/// # Safety
/// Caller retains the control and registered ring, lends immutable disjoint
/// source segments through return, and supplies in-order SEND completions. An
/// error does not retire DMA: the reader must fence outstanding work before
/// freeing registered storage. SDK callbacks never retain stack pointers.
pub(crate) unsafe fn write(
    c: *const WriteContext<'_>,
    id: u64,
    handle: u64,
    extents: &[WriteExtent],
    segments: *const Segment,
    count: usize,
    length: usize,
) -> ClientResult {
    let mut result = result();
    // SAFETY: forward the documented native allocation and callback contracts.
    let mut write = match unsafe { Write::new(c, id, handle, extents, segments, count, length) } {
        Ok(write) => write,
        Err(error) => {
            result.error = error;
            return result;
        }
    };
    if length == 0 {
        return result;
    }
    let outcome = write.run(&mut result);
    finish(&mut result, outcome);
    result
}

#[cfg(test)]
#[path = "client_write_tests.rs"]
mod tests;
