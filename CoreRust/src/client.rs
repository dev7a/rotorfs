//! Client TCP transactions. All framing and response decisions stay in Rust;
//! the Rust reader controller applies session effects using native channel adapters.
use crate::{
    frame::DataHeader,
    protocol::{
        self, TLShareMaximumReadBytes, TLShareMaximumWriteBytes, TLShareOperationRead,
        TLShareOperationWrite, TLSharePayloadBytes,
    },
    response::{Response, transfer_request},
};
use std::{ffi::c_int, slice};

pub(crate) struct ClientContext {
    pub(crate) control: *const crate::control::Control,
}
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
pub(crate) struct ClientResult {
    pub(super) error: c_int,
    pub(super) terminal: bool,
    pub(super) has_partial: bool,
    pub(super) refused_before_data: bool,
    pub(super) response: [u8; size_of::<protocol::TLShareResponseWire>()],
}
pub(super) struct Client<'a> {
    control: &'a crate::control::Control,
    id: u64,
    handle: u64,
    offset: u64,
}
impl<'a> Client<'a> {
    /// # Safety
    /// `c`'s control belongs to the reader and stays alive through the
    /// transaction.
    pub(super) unsafe fn new(
        c: *const ClientContext,
        id: u64,
        handle: u64,
        offset: u64,
        bytes: *const u8,
        length: usize,
        maximum: u64,
    ) -> Result<Self, c_int> {
        // SAFETY: caller supplies an aligned live record or null.
        let c = unsafe { c.as_ref() }.ok_or(libc::EINVAL)?;
        if c.control.is_null()
            || length as u64 > maximum
            || offset > i64::MAX as u64 - length as u64
            || (bytes.is_null() && length != 0)
        {
            return Err(libc::EINVAL);
        }
        Ok(Self {
            // SAFETY: the retained reader owns this control through the request.
            control: unsafe { &*c.control },
            id,
            handle,
            offset,
        })
    }
    fn read(&self, bytes: &mut [u8]) -> Result<(), c_int> {
        // SAFETY: the native callback borrows only this writable range and
        // finishes before returning; no pointer is retained.
        error(unsafe {
            self.control
                .transfer(bytes.as_mut_ptr(), bytes.len(), false, None)
        })
    }
    pub(super) fn write(&self, bytes: &[u8]) -> Result<(), c_int> {
        // SAFETY: the callback reads only the borrowed initialized range.
        error(unsafe {
            self.control
                .transfer(bytes.as_ptr().cast_mut(), bytes.len(), true, None)
        })
    }
    pub(super) fn response(&self) -> Result<Response, c_int> {
        let mut response = Response([0; size_of::<protocol::TLShareResponseWire>()]);
        self.read(&mut response.0)?;
        if !response.valid(self.id) {
            return Err(libc::EPROTO);
        }
        Ok(response)
    }
    pub(super) fn start(
        &self,
        operation: u64,
        length: usize,
        minimum: usize,
        result: &mut ClientResult,
    ) -> Result<bool, c_int> {
        self.write(&transfer_request(
            operation,
            self.id,
            self.handle,
            self.offset,
            length as u64,
        ))?;
        let response = self.response()?;
        if response.status() != 0 {
            result.error = response.status();
            result.response = response.0;
            return Ok(false);
        }
        let transferred = response.transferred();
        if response.handle() != self.handle
            || transferred < minimum as u64
            || transferred > length as u64
            || (minimum < length
                && (self.offset > response.u64(48) || transferred > response.u64(48) - self.offset))
        {
            return Err(libc::EPROTO);
        }
        result.response = response.0;
        Ok(true)
    }
    /// # Safety
    /// Destination is exclusively writable for length bytes, but need not be
    /// initialized. Successful callbacks initialize each admitted payload range.
    unsafe fn receive(
        &self,
        destination: *mut u8,
        length: usize,
        minimum: usize,
        result: &mut ClientResult,
    ) -> Result<(), c_int> {
        if !self.start(TLShareOperationRead as u64, length, minimum, result)? {
            return Ok(());
        }
        // A speculative range can meet a newer EOF than the caller's handle
        // knows. Consume only the admitted response, still requiring all demand.
        let length = Response(result.response).transferred() as usize;
        let mut completed = 0;
        let mut sequence = 0;
        while completed < length {
            let count = (length - completed).min(TLSharePayloadBytes as usize);
            let mut wire = [0; size_of::<protocol::TLShareDataHeader>()];
            self.read(&mut wire)?;
            let h = DataHeader::decode(&wire).ok_or(libc::EPROTO)?;
            if !h.matches(self.id, sequence, self.offset + completed as u64, count) {
                return Err(libc::EPROTO);
            }
            // SAFETY: constructor bounds length, and caller owns this exclusive
            // allocation. Never make a Rust byte reference before native I/O
            // initializes the range; FSKit may provide an uninitialized buffer.
            let bytes = unsafe { destination.add(completed) };
            // SAFETY: lend exactly the validated writable range synchronously.
            // Success guarantees every byte initialized; errors expose no slice.
            let code = unsafe { self.control.transfer(bytes, count, false, None) };
            // Preserve the existing classification of truncated payloads as EPROTO.
            if code != 0 {
                return Err(libc::EPROTO);
            }
            // SAFETY: successful read initialized exactly count bytes. No DMA or
            // native callback retains a borrow after the synchronous read returns.
            let payload = unsafe { slice::from_raw_parts(bytes, count) };
            if !h.intact(payload) {
                return Err(libc::EBADMSG);
            }
            completed += count;
            sequence += 1;
        }
        Ok(())
    }
    fn send(
        &self,
        segments: &[Segment],
        length: usize,
        result: &mut ClientResult,
    ) -> Result<(), c_int> {
        if !self.start(TLShareOperationWrite as u64, length, length, result)? {
            return Ok(());
        }
        let mut cursor = (0usize, 0usize);
        let mut completed = 0usize;
        let mut sequence = 0u64;
        while completed < length {
            let count = (length - completed).min(TLSharePayloadBytes as usize);
            let initial = cursor;
            // TCP checks every payload (frame.rs).
            let mut header = DataHeader::new(
                self.id,
                sequence,
                self.offset + completed as u64,
                count as u32,
            )
            .checked();
            let mut checksum = header.head_sum();
            visit_segments(segments, &mut cursor, count, |bytes| {
                // Each segment continues the CRC of the ones before it.
                checksum = crate::crc::continued(checksum, bytes);
                Ok(())
            })?;
            header.checksum = checksum;
            let mut wire = [0; size_of::<protocol::TLShareDataHeader>()];
            header.encode(&mut wire);
            self.write(&wire)?;
            let mut send_cursor = initial;
            visit_segments(segments, &mut send_cursor, count, |bytes| self.write(bytes))?;
            completed += count;
            sequence += 1;
        }
        // A missing or malformed final answer is EPROTO: the session closes
        // without replaying an uncertain write.
        let response = self.response().map_err(|_| libc::EPROTO)?;
        let status = response.status();
        let same_handle = response.handle() == self.handle;
        // A peer cannot claim a prefix longer than this request. Never feed an
        // impossible prefix into native size/allocation bookkeeping.
        if same_handle && response.transferred() > length as u64 {
            return Err(libc::EPROTO);
        }
        if status != 0 && same_handle {
            result.response = response.0;
            result.has_partial = true;
            if status != libc::EBADMSG && status != libc::EPROTO {
                result.error = status;
                return Ok(());
            }
        }
        if status != 0 || !same_handle || response.transferred() != length as u64 {
            return Err(if status == 0 { libc::EPROTO } else { status });
        }
        result.response = response.0;
        Ok(())
    }
}
fn error(code: c_int) -> Result<(), c_int> {
    if code == 0 { Ok(()) } else { Err(code) }
}
pub(super) fn result() -> ClientResult {
    ClientResult {
        error: 0,
        terminal: false,
        has_partial: false,
        refused_before_data: false,
        response: [0; size_of::<protocol::TLShareResponseWire>()],
    }
}
pub(super) fn finish(result: &mut ClientResult, outcome: Result<(), c_int>) {
    if let Err(error) = outcome {
        result.error = error;
        result.terminal = true;
    }
}
/// # Safety
/// `c`'s control belongs to the reader and stays alive through the call, and
/// the caller owns the destination exclusively throughout all synchronous
/// native callbacks. No borrow survives the call.
/// `minimum` is the demanded prefix; a shorter speculative tail is accepted only
/// within the response's current EOF. Exact reads pass `minimum == length`.
pub(crate) unsafe fn read_tcp(
    c: *const ClientContext,
    id: u64,
    handle: u64,
    offset: u64,
    bytes: *mut u8,
    length: usize,
    minimum: usize,
) -> ClientResult {
    let mut result = result();
    if minimum > length {
        result.error = libc::EINVAL;
        return result;
    }
    // SAFETY: forwards the context and destination contracts stated above.
    let client = match unsafe {
        Client::new(
            c,
            id,
            handle,
            offset,
            bytes,
            length,
            TLShareMaximumReadBytes as u64,
        )
    } {
        Ok(client) => client,
        Err(error) => {
            result.error = error;
            return result;
        }
    };
    // SAFETY: constructor validates bounds; caller guarantees an exclusive
    // writable range. receive creates byte slices only after initializing I/O.
    let outcome = unsafe { client.receive(bytes, length, minimum, &mut result) };
    finish(&mut result, outcome);
    result
}
// Visits a validated layout without joining payloads or allocating per frame.
fn visit_segments(
    segments: &[Segment],
    cursor: &mut (usize, usize),
    mut length: usize,
    mut visit: impl FnMut(&[u8]) -> Result<(), c_int>,
) -> Result<(), c_int> {
    while length != 0 {
        let segment = &segments[cursor.0];
        let count = length.min(segment.length - cursor.1);
        if count != 0 {
            // SAFETY: write_segments validated the complete immutable layout;
            // current interval lies within this retained backing allocation.
            let bytes = unsafe { slice::from_raw_parts(segment.bytes.add(cursor.1), count) };
            visit(bytes)?;
            cursor.1 += count;
            length -= count;
        }
        if cursor.1 == segment.length {
            cursor.0 += 1;
            cursor.1 = 0;
        }
    }
    Ok(())
}

/// # Safety
/// Every nonempty segment is initialized and remains immutable through all
/// synchronous control callbacks. The admitted operation retains the control.
pub(crate) unsafe fn write_segments(
    c: *const ClientContext,
    id: u64,
    handle: u64,
    offset: u64,
    segments: &[Segment],
    length: usize,
) -> ClientResult {
    let mut result = result();
    let mut total = 0usize;
    for segment in segments {
        if segment.length > length.saturating_sub(total)
            || (segment.length != 0 && segment.bytes.is_null())
        {
            result.error = libc::EINVAL;
            return result;
        }
        total += segment.length;
    }
    if total != length {
        result.error = libc::EINVAL;
        return result;
    }
    // SAFETY: individual source ranges were validated above. The constructor
    // checks transaction bounds only; it does not dereference its byte pointer.
    let client = match unsafe {
        Client::new(
            c,
            id,
            handle,
            offset,
            std::ptr::NonNull::<u8>::dangling().as_ptr(),
            length,
            TLShareMaximumWriteBytes as u64,
        )
    } {
        Ok(client) => client,
        Err(error) => {
            result.error = error;
            return result;
        }
    };
    let outcome = client.send(segments, length, &mut result);
    finish(&mut result, outcome);
    result
}

#[cfg(test)]
#[path = "client_tests.rs"]
mod tests;
