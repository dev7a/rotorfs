//! A lane's server write over fixed-length cells. The lane (server.rs) took
//! the WRITE request and the server's checks admitted it; this module takes
//! the write's DATA cells, writes the file and sends the window ACKs, and
//! returns what the caller's FINAL carries. A write the checks refuse never
//! comes here: the caller answers it with `finish`, and the lane drops the
//! DATA the client sent before it saw the refusal.
//!
//! Cell 0 is the write's table of file ranges, always checked. The data
//! follows from cell 1, a full payload each and the last one the rest, and
//! fills the table's ranges in order. The lane holds every cell to the
//! sequence, offset and length the request gives it, and hands each over in
//! a slot of its staging, where the thread that runs the link copied the
//! payload as the cell landed (server.rs): the file is written straight
//! from those slots.
//!
//! A run is the data cells of one TLSharePayloadBytes of the write's data,
//! 16 cells, or fewer where the write or a retry ends or starts inside it.
//! Once a run's last cell landed it is committed with one pwritev per file
//! range it crosses, whose vectors are the cells' payloads where they lie,
//! and its staging slots are free again. The transfer holds one run's
//! slots at most, and frees every slot of a window before it sends that
//! window's ACK, so the staging holds the window the client sends next.
//! The staging has one run more than a window and its table, for the run a
//! transfer still holds when its client cancels the write and sends the
//! next one's first window at once.
//!
//! The data arrives in windows of TLShareWindowMessages runs, 192 cells,
//! and the table travels with the first. After each window but the last the
//! server sends an ACK with the next cell's index, and the client sends the
//! next window when it has it. A cell whose payload failed its check is not
//! committed, nor is any cell after it in its window: the cells before it
//! are, the rest of the window is received and dropped, and the ACK carries
//! EBADMSG and that cell's index, from which the client sends again. A
//! window may be asked for again TLShareMaximumRetries times in a row,
//! counted anew once a window ends clean.
//!
//! A write ends early on a file error, on a table that passed its check and
//! names no valid ranges (EPROTO), and on a spent retry budget (EBADMSG):
//! the result carries the error, no ACK follows, and the caller's FINAL
//! closes the write, after which the lane drops its DATA that still
//! arrives. An error of the lane itself ends the write as a transport
//! error, with no FINAL: the lane is over.
//!
//! A write its client cancels ends at once: the lane closed it, with its
//! FINAL, and dropped its cells that waited. The run that was not committed
//! is discarded, what was committed stays in the file, and the result says
//! `cancelled`. The lane goes on.
use super::server::{Event, Lane, STAGED};
use crate::protocol::{
    self, TLShareMaximumRetries, TLShareMaximumWriteBytes, TLShareMaximumWriteExtents, WriteExtent,
};
use errno::errno;
use std::{ffi::c_int, mem::offset_of, ptr, slice};

const PAYLOAD: usize = protocol::TLShareCellPayloadBytes as usize;
const RESPONSE: usize = size_of::<protocol::TLShareResponseWire>();
/// The data cells of one run at most.
const RUN: usize = protocol::TLSharePayloadBytes as usize / PAYLOAD;
/// The data cells of one window.
const WINDOW: u64 = protocol::TLShareWindowMessages as u64 * RUN as u64;
const _: () = assert!(RUN == 16 && WINDOW == 192);
// The staging holds a window, the table that travels with the first, and
// the run a transfer may hold of a write its client cancelled.
const _: () = assert!(1 + WINDOW as usize + RUN == STAGED);

/// What a write did, for its caller's FINAL.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct WriteResult {
    /// The data bytes committed: the write's first ones, in order.
    pub(crate) written: u64,
    /// The retry ACKs sent.
    pub(crate) retries: u64,
    /// Zero, or the error that ended the write and that its FINAL carries: a
    /// file's errno, EPROTO for a table that names no valid ranges, EBADMSG
    /// for a spent retry budget.
    pub(crate) status: c_int,
    /// Zero, or the error that ended the lane. No FINAL follows it.
    pub(crate) transport_error: c_int,
    /// The client cancelled the write, and the lane sent its FINAL: the
    /// caller sends none. The lane goes on.
    pub(crate) cancelled: bool,
}

/// One DATA cell that landed: its staging slot, which the transfer holds
/// until it frees it, the offset its header carries, its payload's bytes,
/// and whether the payload passed its check.
struct Cell {
    slot: u16,
    offset: u64,
    payload: usize,
    intact: bool,
}

struct Transfer<'l, 'a> {
    lane: &'l mut Lane<'a>,
    fd: c_int,
    id: u64,
    count: usize,
    length: u64,
    /// The ranges the table names, and the data offset each starts at, once
    /// cell 0 passed.
    table: Option<(Vec<WriteExtent>, Vec<u64>)>,
    /// The staging slots of the run's cells that landed and are not
    /// committed, in order. Every cell but the last is a full payload.
    slots: [u16; RUN],
    held: usize,
    /// The data offset of the run's first byte, and the run's bytes.
    start: u64,
    bytes: usize,
    /// The client cancelled the write.
    cancelled: bool,
}
impl Transfer<'_, '_> {
    /// Waits for cell `sequence` of the write, each cell for as long as the
    /// lane's timeout. The lane's error ends the write, and so does any
    /// other event: a write is open alone, and the lane hands its cells out
    /// in order. The write's CANCEL ends it as cancelled.
    fn cell(&mut self, sequence: u64) -> Result<Cell, c_int> {
        let event = match self.lane.poll()? {
            Some(event) => event,
            None => {
                let deadline = self.lane.clock() + self.lane.timeout();
                self.lane.wait(deadline)?
            }
        };
        match event {
            Event::Data {
                id,
                sequence: found,
                offset,
                slot,
                payload,
                intact,
            } => {
                if id != self.id || found != sequence {
                    self.lane.free(&[slot]);
                    return Err(libc::EPROTO);
                }
                Ok(Cell {
                    slot,
                    offset,
                    payload: payload as usize,
                    intact,
                })
            }
            Event::Cancel { id } if id == self.id => {
                self.cancelled = true;
                Err(libc::ECANCELED)
            }
            _ => Err(libc::EPROTO),
        }
    }
    /// Queues a window's ACK. A write the lane has closed takes none: its
    /// client cancelled it.
    fn ack(&mut self, next: u64, status: c_int) -> Result<(), c_int> {
        let queued = self.lane.ack(self.id, next, status);
        if queued.is_err() && self.lane.cancelled(self.id) {
            self.cancelled = true;
        }
        queued
    }
    /// Takes the table from cell 0, whose payload passed its check. False
    /// for one that cannot be the write's (protocol.rs, write_extents_valid).
    fn tabled(&mut self, cell: &Cell) -> bool {
        // SAFETY: the cell's payload was copied whole into this slot of
        // the lane's staging, which the transfer holds: nothing writes it
        // meanwhile.
        let payload = unsafe { slice::from_raw_parts(self.lane.staged(cell.slot), cell.payload) };
        let Some(extents) = protocol::write_extents(payload, self.count, self.length) else {
            return false;
        };
        let starts = extents
            .iter()
            .scan(0, |start, extent| {
                let first = *start;
                *start += extent.length;
                Some(first)
            })
            .collect();
        self.table = Some((extents, starts));
        true
    }
    /// Adds a data cell to the run: the next one, right after the run's
    /// last.
    fn hold(&mut self, cell: &Cell) {
        if self.held == 0 {
            self.start = cell.offset;
        }
        debug_assert_eq!(cell.offset, self.start + self.bytes as u64);
        self.slots[self.held] = cell.slot;
        self.held += 1;
        self.bytes += cell.payload;
    }
    /// Frees the run's staging slots.
    fn release(&mut self) {
        self.lane.free(&self.slots[..self.held]);
        self.held = 0;
        self.bytes = 0;
    }
    /// Commits the run and gives its slots back. A file error is the
    /// result's status, with the bytes written before it counted.
    fn commit(&mut self, result: &mut WriteResult) -> Result<(), c_int> {
        let committed = self.write(result);
        self.release();
        committed
    }
    /// Writes the run into the ranges it falls in: one pwritev per range it
    /// crosses, and one more after each short write.
    fn write(&self, result: &mut WriteResult) -> Result<(), c_int> {
        if self.held == 0 {
            return Ok(());
        }
        let Some((extents, starts)) = self.table.as_ref() else {
            result.status = libc::EPROTO;
            return Ok(());
        };
        // Where each of the run's cells lies in the staging.
        let mut places = [ptr::null::<u8>(); RUN];
        for (place, &slot) in places.iter_mut().zip(&self.slots[..self.held]) {
            *place = self.lane.staged(slot);
        }
        let mut done = 0;
        while done < self.bytes {
            let at = self.start + done as u64;
            // The range holding data offset `at`: the last that starts at or
            // before it.
            let index = starts.partition_point(|&start| start <= at) - 1;
            let within = at - starts[index];
            let piece = (self.bytes - done).min((extents[index].length - within) as usize);
            let mut vectors = [libc::iovec {
                iov_base: ptr::null_mut(),
                iov_len: 0,
            }; RUN];
            let mut count = 0;
            let (mut cell, mut skip, mut left) = (done / PAYLOAD, done % PAYLOAD, piece);
            while left != 0 {
                let length = (PAYLOAD - skip).min(left);
                // SAFETY: within the payload in a slot of the lane's
                // staging; the piece ends within the run's bytes.
                let base = unsafe { places[cell].add(skip) };
                vectors[count] = libc::iovec {
                    iov_base: base.cast_mut().cast(),
                    iov_len: length,
                };
                count += 1;
                cell += 1;
                skip = 0;
                left -= length;
            }
            // SAFETY: the synchronous pwritev borrows only the payloads of
            // staging slots the transfer holds: the lane puts no cell in
            // one, and nothing writes it, before this function returns.
            let n = unsafe {
                libc::pwritev(
                    self.fd,
                    vectors.as_ptr(),
                    count as c_int,
                    (extents[index].offset + within) as libc::off_t,
                )
            };
            if n < 0 {
                let error = nonzero(errno().0);
                if error != libc::EINTR {
                    result.status = error;
                    return Ok(());
                }
                // An interrupted write is made again while the lane lives.
                // A lane that is stopping, or whose channel closed, writes
                // no more.
                if let Err(ended) = self.lane.live() {
                    result.status = error;
                    return Err(ended);
                }
                continue;
            }
            if n == 0 || n as usize > piece {
                result.status = libc::EIO;
                return Ok(());
            }
            done += n as usize;
            result.written += n as u64;
        }
        Ok(())
    }
    fn run(&mut self, result: &mut WriteResult) -> Result<(), c_int> {
        // The table, then the data.
        let cells = 1 + crate::cell::cells(self.length);
        let mut end = cells.min(1 + WINDOW);
        let mut sequence = 0;
        let mut consecutive = 0;
        while sequence < cells {
            let mut bad = None;
            for current in sequence..end {
                let cell = self.cell(current)?;
                if bad.is_some() || !cell.intact {
                    self.lane.free(&[cell.slot]);
                    // The cells before the first bad one are committed. The
                    // window is received to its end, so the retry ACK finds
                    // the client with nothing of it left to send.
                    if bad.is_none() {
                        bad = Some(current);
                        self.commit(result)?;
                        if result.status != 0 {
                            return Ok(());
                        }
                    }
                } else if current == 0 {
                    // A table that passed its check but names no valid
                    // ranges is the client's protocol error.
                    let tabled = self.tabled(&cell);
                    self.lane.free(&[cell.slot]);
                    if !tabled {
                        result.status = libc::EPROTO;
                        return Ok(());
                    }
                } else {
                    self.hold(&cell);
                    // A run ends with its 16th cell or with the write. A
                    // window ends with a run.
                    if current.is_multiple_of(RUN as u64) || current + 1 == cells {
                        self.commit(result)?;
                        if result.status != 0 {
                            return Ok(());
                        }
                    }
                }
            }
            if let Some(bad) = bad {
                // A spent retry budget ends the write without an ACK: the
                // caller's FINAL carries it.
                if consecutive >= TLShareMaximumRetries as u64 {
                    result.status = libc::EBADMSG;
                    return Ok(());
                }
                consecutive += 1;
                result.retries += 1;
                self.ack(bad, libc::EBADMSG)?;
                sequence = bad;
                continue;
            }
            consecutive = 0;
            sequence = end;
            if sequence < cells {
                end = cells.min(end + WINDOW);
                self.ack(sequence, 0)?;
            }
        }
        Ok(())
    }
}
fn nonzero(error: c_int) -> c_int {
    if error == 0 { libc::EIO } else { error }
}

/// Receives the open write `id`, whose table names `count` ranges and whose
/// data is `length` bytes, as its REQUEST said, and commits it to `fd`: the
/// window ACKs leave on the lane, and the caller answers with the FINAL
/// (`finish`), whose written bytes are the data committed. The link posts
/// each ACK; the client sends no more of the write until it has it.
///
/// With a transport error the lane is over: the caller sends no FINAL. The
/// transfer holds no slot when this returns. EINVAL, as a transport error,
/// for a request that is not open and for a count or a length no WRITE
/// request carries.
///
/// A write its client cancelled, before this call or during it, returns as
/// `cancelled`, with no transport error: the lane sent its FINAL, the
/// caller sends none, and the cells that were not committed are discarded.
pub(crate) fn receive(
    lane: &mut Lane<'_>,
    fd: c_int,
    id: u64,
    count: usize,
    length: u64,
) -> WriteResult {
    let mut result = WriteResult::default();
    if !lane.open(id) {
        result.cancelled = lane.cancelled(id);
        if !result.cancelled {
            result.transport_error = libc::EINVAL;
        }
        return result;
    }
    if !(1..=TLShareMaximumWriteExtents as usize).contains(&count)
        || !(1..=TLShareMaximumWriteBytes as u64).contains(&length)
    {
        result.transport_error = libc::EINVAL;
        return result;
    }
    let mut transfer = Transfer {
        lane,
        fd,
        id,
        count,
        length,
        table: None,
        slots: [0; RUN],
        held: 0,
        start: 0,
        bytes: 0,
        cancelled: false,
    };
    let run = transfer.run(&mut result);
    // A run the lane's error or the write's CANCEL cut short is not
    // committed.
    transfer.release();
    if transfer.cancelled {
        result.cancelled = true;
    } else {
        result.transport_error = run.err().unwrap_or(0);
    }
    result
}

/// Answers the open write `id` with its FINAL, which carries `response`, a
/// response record, and the record's status, then waits for its SEND's
/// completion. `refused` says the server's checks refused the write before
/// it took any of its data; a refusal's status is an errno. The write is
/// closed: the lane drops its DATA that still arrives, until the next
/// REQUEST.
///
/// EINVAL for a request that is not open, a status that is no errno, and a
/// refusal with status 0; none queues a FINAL. Any other error ended the
/// lane. A write its client cancelled before this call has the lane's
/// FINAL, with ECANCELED: none is queued here, and the call succeeds.
pub(crate) fn finish(
    lane: &mut Lane<'_>,
    id: u64,
    refused: bool,
    response: &[u8; RESPONSE],
) -> Result<(), c_int> {
    let status =
        crate::big_endian::u32_at(response, offset_of!(protocol::TLShareResponseWire, status));
    let status = c_int::try_from(status).map_err(|_| libc::EINVAL)?;
    if let Err(error) = lane.last(id, status, refused, Some(response)) {
        return if lane.cancelled(id) {
            Ok(())
        } else {
            Err(error)
        };
    }
    let deadline = lane.clock() + lane.timeout();
    lane.settle(deadline)
}

#[cfg(test)]
#[path = "server_write_tests.rs"]
mod tests;
