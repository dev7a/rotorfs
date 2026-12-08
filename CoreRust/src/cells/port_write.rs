//! The extension's write over fixed-length cells, through the lane's port to
//! the Agent (port.rs): one WRITE, alone on the lane, then its cells, and
//! the write's end.
//!
//! Cell 0 is the table of the file ranges, and the data of those ranges
//! follows back to back from cell 1, a full payload each and the last one
//! the rest. The write takes a slot of the lane's pool for each cell,
//! copies the payload into it once, after the room of a cell's header, and
//! feeds the cells to the port in order. The Agent copies each payload out,
//! builds the cell's header and sends it, in the server's windows, and takes
//! the server's ACKs. The port owns a fed slot until the Agent took its
//! cell and gives it back to the pool itself; it lets the write run at most
//! TLRegionSeatFeed cells ahead of the Agent, and a feed past that waits.
//!
//! When the server found a window bad the port reports a retry: an ACK with
//! EBADMSG and the first cell to send again. Every slot the port held is
//! back in the pool, and the write prepares the cells again from there,
//! from its caller's segments. The server bounds the retries of a write: it
//! ends one that spent them.
//!
//! The write ends with its FINAL, whose status and response record the port
//! hands over. It may come at any time. One with `Refused` answers the
//! request: the server took none of the data. One with a file error may
//! come before the write's last cell. Either way the port drops the cells
//! the Agent has not taken and the write feeds no more.
//!
//! A wait of the port that passes its deadline gives the write up and no
//! other request: the port cancels it, takes every slot it held back into
//! the pool, and goes on. The write fails with EIO, and its commit is
//! unknown.
use super::{
    port::{Answer, Seat},
    port_io::Io,
};
use crate::{
    cell,
    client::{ClientResult, Segment, finish, result},
    protocol::{self, WriteExtent},
    response::Response,
};
use std::{ffi::c_int, ptr, slice};

const HEADER: usize = protocol::TLShareCellHeaderBytes as usize;
const RETRY: u32 = libc::EBADMSG as u32;

struct Write<'a> {
    io: &'a Io<'a>,
    /// The file ranges, whose data the segments hold back to back.
    extents: &'a [WriteExtent],
    segments: &'a [Segment],
    id: u64,
    handle: u64,
    length: usize,
    /// The segment that holds the data byte copied last, and where that
    /// segment starts in the data.
    cursor: usize,
    start: usize,
}
impl<'a> Write<'a> {
    /// # Safety
    /// Each segment's bytes are live and unchanged through the write.
    unsafe fn new(
        io: &'a Io<'a>,
        id: u64,
        handle: u64,
        extents: &'a [WriteExtent],
        segments: &'a [Segment],
        length: usize,
    ) -> Result<Self, c_int> {
        if !io.sound()
            || length as u64 > protocol::TLShareMaximumWriteBytes as u64
            || (length != 0 && !protocol::write_extents_valid(extents, length as u64))
            || (length == 0 && !extents.is_empty())
        {
            return Err(libc::EINVAL);
        }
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
            io,
            extents,
            segments,
            id,
            handle,
            length,
            cursor: 0,
            start: 0,
        })
    }
    /// Prepares cell `sequence` in a slot it takes from the pool, for the
    /// port to feed: the table for cell 0, a payload of data after it.
    fn prepare(&mut self, sequence: u64) -> Result<u16, c_int> {
        let place = cell::write_cell(self.extents.len(), self.length as u64, sequence);
        let (offset, bytes) = place.ok_or(libc::EINVAL)?;
        let bytes = bytes as usize;
        let pool = self.io.pool;
        let mut slot = [0];
        // The port holds a window of fed cells at most, and the pool keeps
        // slots for them beside the cache's.
        if !pool.take(&mut slot) {
            return Err(libc::ENOBUFS);
        }
        let slot = slot[0];
        // The payload goes after the header's place, under the watermark.
        pool.mark(slot, pool.dirty(slot).max(HEADER + bytes));
        // SAFETY: a slot of the port's live slab, at least a cell long,
        // which the write alone holds until the port takes it.
        let destination = unsafe { pool.at(slot).add(HEADER) };
        if sequence == 0 {
            // SAFETY: the table fits a cell's payload (cell::write_cell),
            // within the slot the write holds, which is disjoint from the
            // borrowed ranges; no slice survives the call.
            let table = unsafe { slice::from_raw_parts_mut(destination, bytes) };
            protocol::encode_write_extents(self.extents, table);
        } else {
            self.copy(offset as usize, destination, bytes);
        }
        Ok(slot)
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
            // SAFETY: validated immutable source segments cover the request
            // and are disjoint from the slot the write holds. No slice
            // covers a slot.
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
    /// The errno of a call of the port that failed. A write the port gave
    /// up at a wait's deadline, on a port that goes on, fails with EIO.
    fn failed(&self, error: c_int) -> c_int {
        if error == libc::ETIMEDOUT && self.io.port.ended() == 0 {
            libc::EIO
        } else {
            error
        }
    }
    /// Feeds cells first..end, in order. The cell the write is at, short of
    /// `end` once an answer waits: the write's end or a retry, for which
    /// the port dropped that cell.
    fn stream(&mut self, seat: Seat, first: u64, end: u64) -> Result<u64, c_int> {
        for sequence in first..end {
            let slot = self.prepare(sequence)?;
            // The port owns the slot from here, whatever it returns.
            let fed = self
                .io
                .port
                .feed(seat, sequence, slot, self.io.pool, self.io.live)
                .map_err(|error| self.failed(error))?;
            if !fed {
                return Ok(sequence);
            }
        }
        Ok(end)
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
    /// Judges the write's FINAL. `complete`: the write fed its last cell
    /// before it.
    fn last(
        &self,
        status: u32,
        refused: bool,
        response: Option<[u8; size_of::<protocol::TLShareResponseWire>()]>,
        complete: bool,
        result: &mut ClientResult,
    ) -> Result<(), c_int> {
        let status = status as c_int;
        let response = response.map(Response);
        // A response record names the write and carries the FINAL's status.
        if response
            .as_ref()
            .is_some_and(|response| !response.valid(self.id) || response.status() != status)
        {
            return Err(libc::EPROTO);
        }
        if refused {
            // A refusal answers the request: it has an errno, and it names
            // no handle and no bytes.
            if status == 0
                || response
                    .is_some_and(|response| response.handle() != 0 || response.transferred() != 0)
            {
                return Err(libc::EPROTO);
            }
            result.error = status;
            result.refused_before_data = true;
            return Ok(());
        }
        // Only a refusal leaves its response out.
        let response = response.ok_or(libc::EPROTO)?;
        if response.handle() != self.handle {
            return Err(libc::EPROTO);
        }
        if status != 0 {
            return self.partial(response, result);
        }
        if !complete || response.transferred() != self.length as u64 {
            return Err(libc::EPROTO);
        }
        result.response = response.0;
        Ok(())
    }
    fn run(&mut self, result: &mut ClientResult) -> Result<(), c_int> {
        let (port, pool, live) = (self.io.port, self.io.pool, self.io.live);
        // The table, then the data.
        let cells = 1 + cell::cells(self.length as u64);
        let request = cell::Request {
            operation: protocol::TLShareCellOperationWrite,
            count: self.extents.len() as u32,
            handle: self.handle,
            length: self.length as u64,
            ..cell::Request::default()
        };
        let seat = self.io.open_write(self.id, &request)?;
        let mut next = 0;
        loop {
            // The data follows the WRITE at once: the Agent sends the cells
            // as it takes them, and the server takes them as they land.
            next = self.stream(seat, next, cells)?;
            // The write's end, or a retry: nothing else answers a write.
            let answer = port
                .answer(seat, true, pool, live)
                .map_err(|error| self.failed(error))?;
            match answer.ok_or(libc::EPROTO)? {
                // The server saw the cells below `next`, and wants the ones
                // from `again` on once more.
                Answer::Ack {
                    next: again,
                    status: RETRY,
                } if again < next => next = again,
                Answer::Ack { .. } => return Err(libc::EPROTO),
                Answer::Final {
                    status,
                    refused,
                    response,
                } => return self.last(status, refused, response, next == cells, result),
            }
        }
    }
}
/// Writes `length` bytes, the concatenation of `segments`, into the file
/// ranges `extents` of `handle`, which they fill in order, as request `id`.
/// A write of no bytes opens nothing. An error with `terminal` leaves the
/// write's commit unknown, and its caller ends the session: the port's
/// errors, a ring's and a pool without a free slot among them, and EIO for a
/// write the port gave up at a wait's deadline, whose seat is free and
/// whose slots are back in the pool. A refused
/// write and a file error in the FINAL are the request's alone: the write's
/// seat is free and every slot it took is back in the pool.
///
/// # Safety
/// Each segment's bytes are initialized and stay unchanged through return.
pub(crate) unsafe fn write(
    io: &Io,
    id: u64,
    handle: u64,
    extents: &[WriteExtent],
    segments: &[Segment],
    length: usize,
) -> ClientResult {
    let mut result = result();
    // SAFETY: the caller's live segments.
    let mut write = match unsafe { Write::new(io, id, handle, extents, segments, length) } {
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
#[path = "port_write_tests.rs"]
mod tests;
