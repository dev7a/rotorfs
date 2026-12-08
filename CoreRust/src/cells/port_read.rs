//! The extension's stream read over fixed-length cells, through the lane's
//! port to the Agent (port.rs): one READ for up to a range's banks, alone on
//! the lane.
//!
//! A read's cells are grouped by bank: 3 MiB of the range each, and the
//! last one the rest. The read takes a slot of the lane's pool for every
//! cell before it opens the request, and lists them with the OPEN, in the
//! order of the read's data. The Agent lands the cells in windows, checks
//! each payload, hands each cell over under its slot, where it landed in
//! the slab of the lane's link, acknowledges each window,
//! asks again for a pass with a bad payload, and counts in the seat's
//! `ready` the cells of the groups that are whole and intact, in order. The
//! read waits for the count group by group and publishes each group's slots
//! as its bank's table, in the order of its data. A reader copies from a
//! bank while later groups still land. After the last group the read waits
//! for the request's end, which the Agent says once its closing ACK is
//! queued, and closes the seat.
//!
//! A read the server refused, and one the Agent failed, are closed when the
//! port reports them, and so is a read the port gave up when a wait for it
//! passed its deadline: the port cancelled it and goes on, and the read
//! fails with EIO. The read then releases the banks it did not publish and
//! gives their groups' slots back to the pool. A port that ended keeps
//! those slots out of the pool: the Agent may still write them, and they go
//! with the lane's region. So do the slots of a read that its cache ended,
//! whose request stays open: its caller ends the session.
use super::{
    port::{Fault, Seat},
    port_io::Io,
};
use crate::{
    cache::{self, TLRemoteReaderCacheBankCount},
    cell,
    protocol::{self, READ_SUCCESSOR_LEAD_GROUPS},
    region,
};
use std::{ffi::c_int, time::Instant};

const PAYLOAD: u64 = protocol::TLShareCellPayloadBytes as u64;
/// The cells of one bank, which a read publishes together: a bank's whole
/// table (cache::CELLS).
const GROUP: usize = cache::CELLS;
const _: () = assert!(
    GROUP as u64 * PAYLOAD == protocol::TLRangeDepth as u64 * protocol::TLRangePayloadBytes as u64
);
/// The cells of a READ's window: the Agent acknowledges each one, and the
/// read reserves again the banks of the next.
const WINDOW: u64 =
    protocol::TLRangeWindowMessages as u64 * protocol::TLRangePayloadBytes as u64 / PAYLOAD;
const RANGE_BANKS: usize = cache::TLRemoteReaderRangeBankCount as usize;
/// The most cells one read's data takes: a stream read's banks, full, a
/// slot of its seat for each.
pub(crate) const CELLS: usize = RANGE_BANKS * GROUP;
// A window is whole banks, and a seat lists a read's slots.
const _: () = assert!(WINDOW.is_multiple_of(GROUP as u64));
const _: () = assert!(CELLS <= region::SEAT_SLOTS);

/// A successor stream range reserved while the current range is finishing, so
/// `port_read` can pre-open it on the second read seat ahead of the closing
/// ACK.
pub(crate) struct StagedRange {
    pub(crate) id: u64,
    pub(crate) handle: u64,
    pub(crate) offset: u64,
    pub(crate) length: u64,
    pub(crate) banks: [u32; RANGE_BANKS],
    pub(crate) bank_count: usize,
}

/// What a read needs of the lane's cache and fence. The reader serializes
/// the cache under its worker's condition; the read's caller reserved the
/// banks the read publishes into.
pub(crate) trait ReadState {
    /// Before a read's OPEN on its idle lane: zero, or ENOTCONN once the
    /// lane is fenced (verbs::ready).
    fn ready(&self) -> c_int;
    /// Publishes `bank` with the slots that hold its cells, in the order of
    /// its data. A published bank takes them; a refused one leaves them with
    /// the caller.
    fn publish(&self, bank: u32, offset: u64, length: u32, slots: &[u16]) -> bool;
    /// Releases a reserved bank whose group never became ready.
    fn discard(&self, bank: u32);
    /// Reserves again the banks of the cells the next window receives.
    fn rearm(&self, banks: &[u32]) -> bool;
    /// Reserves the next contiguous sequential prefetch range while the
    /// current range finishes, if policy and cache capacity permit.
    fn stage_next(&self) -> Option<StagedRange> {
        None
    }
    /// Promotes a previously staged range into the active stream range once
    /// the current range has ended cleanly, or returns `false` if it must be
    /// cancelled and discarded instead.
    fn promote_staged(&self) -> bool {
        false
    }
    /// Releases a previously staged range's reserved banks without promoting
    /// it.
    fn abort_staged(&self) {}
}

struct Staged {
    range: StagedRange,
    seat: Seat,
    slots: [u16; CELLS],
    cells: usize,
}

fn cancel_staged<C: ReadState>(io: &Io, cache: &C, seat: Seat, slots: &[u16], abort_cache: bool) {
    if abort_cache {
        cache.abort_staged();
    }
    if io.port.ended() == 0 && io.port.cancel(seat, io.live).is_ok() {
        io.give(slots);
    }
}

struct Read<'a, C> {
    cache: &'a C,
    io: &'a Io<'a>,
    banks: &'a [u32],
    id: u64,
    offset: u64,
    length: u64,
    /// The cells of the read's data.
    cells: u64,
}
impl<'a, C: ReadState> Read<'a, C> {
    fn new(
        io: &'a Io<'a>,
        cache: &'a C,
        id: u64,
        offset: u64,
        length: usize,
        banks: &'a [u32],
    ) -> Result<Self, c_int> {
        let length = length as u64;
        if length == 0
            || length > CELLS as u64 * PAYLOAD
            || offset > i64::MAX as u64 - length
            || !io.sound()
        {
            return Err(libc::EINVAL);
        }
        let cells = cell::cells(length);
        if banks.len() as u64 != cells.div_ceil(GROUP as u64) {
            return Err(libc::EINVAL);
        }
        for (i, bank) in banks.iter().enumerate() {
            if *bank as u64 >= TLRemoteReaderCacheBankCount as u64 || banks[..i].contains(bank) {
                return Err(libc::EINVAL);
            }
        }
        Ok(Self {
            cache,
            io,
            banks,
            id,
            offset,
            length,
            cells,
        })
    }
    /// The bank of the group that starts at cell `first`.
    fn bank(&self, first: u64) -> u32 {
        self.banks[(first / GROUP as u64) as usize]
    }
    /// Takes a slot for each cell of the read into `slots` and opens the
    /// request with them. A read that did not open took no slot.
    fn start(&self, handle: u64, slots: &mut [u16]) -> Result<Seat, c_int> {
        // The lane may have been idle since its link went down: a fenced
        // lane starts nothing.
        if self.cache.ready() != 0 {
            return Err(libc::EIO);
        }
        if !self.io.pool.take(slots) {
            return Err(libc::ENOBUFS);
        }
        let request = cell::Request {
            operation: protocol::TLShareCellOperationRead,
            handle,
            offset: self.offset,
            length: self.length,
            ..cell::Request::default()
        };
        let seat = self.io.open(self.id, &request, slots);
        if seat.is_err() {
            // The Agent was told of none of them.
            self.io.pool.give(slots);
        }
        seat
    }
    /// Ends a read the port reported ended, with the groups from cell
    /// `first` on unpublished: their banks are released, and their slots go
    /// back to the pool unless the port ended. A refusal is the server's
    /// errno, and any other end is EIO.
    fn closed(&self, fault: Fault, first: u64, slots: &[u16]) -> c_int {
        for group in (first..self.cells).step_by(GROUP) {
            self.cache.discard(self.bank(group));
        }
        self.io.give(&slots[first as usize..]);
        match fault {
            Fault::Refused(status) => status,
            Fault::Failed(_) => libc::EIO,
        }
    }
    fn try_stage(&self) -> Option<Staged> {
        let range = self.cache.stage_next()?;
        let cells = cell::cells(range.length) as usize;
        if range.length == 0
            || cells == 0
            || cells > CELLS
            || range.bank_count == 0
            || range.bank_count > RANGE_BANKS
            || range.bank_count as u64 != (cells as u64).div_ceil(GROUP as u64)
            || range.offset > i64::MAX as u64 - range.length
        {
            self.cache.abort_staged();
            return None;
        }
        let mut slots = [0_u16; CELLS];
        if !self.io.pool.take(&mut slots[..cells]) {
            self.cache.abort_staged();
            return None;
        }
        let request = cell::Request {
            operation: protocol::TLShareCellOperationRead,
            handle: range.handle,
            offset: range.offset,
            length: range.length,
            ..cell::Request::default()
        };
        let started = Instant::now();
        let opened = self.io.open(range.id, &request, &slots[..cells]);
        crate::read_profile::record_control(crate::read_profile::elapsed_ns(started));
        match opened {
            Ok(seat) => Some(Staged {
                range,
                seat,
                slots,
                cells,
            }),
            Err(_) => {
                // The Agent was told of none of them.
                self.io.pool.give(&slots[..cells]);
                self.cache.abort_staged();
                None
            }
        }
    }
    fn run(
        &self,
        seat: Seat,
        slots: &[u16],
        waited: &mut u64,
        staged: &mut Option<Staged>,
    ) -> Result<(), c_int> {
        let (port, live) = (self.io.port, self.io.live);
        let mut first = 0;
        while first < self.cells {
            let count = (self.cells - first).min(GROUP as u64);
            let end = first + count;
            let started = Instant::now();
            let ready = port.wait(seat, end as u32, live);
            *waited = waited.saturating_add(crate::read_profile::elapsed_ns(started));
            ready.map_err(|fault| self.closed(fault, first, slots))?;
            // The Agent counted the group ready: each of its cells is whole
            // in its slot, which the Agent writes no more.
            let bytes = (self.length - first * PAYLOAD).min(count * PAYLOAD) as u32;
            let group = &slots[first as usize..end as usize];
            if !self.cache.publish(
                self.bank(first),
                self.offset + first * PAYLOAD,
                bytes,
                group,
            ) {
                // A refused publication leaves the group's slots with the
                // read, which gives them back.
                self.io.pool.give(group);
                return Err(libc::ECANCELED);
            }
            first = end;
            if first < self.cells && first.is_multiple_of(WINDOW) {
                let next = (self.cells - first).min(WINDOW);
                let start = (first / GROUP as u64) as usize;
                let banks = &self.banks[start..start + next.div_ceil(GROUP as u64) as usize];
                // Only unpublished, request-owned banks are reusable.
                if !self.cache.rearm(banks) {
                    return Err(libc::EIO);
                }
            }
            // Pre-stage the next 24 MiB stream READ on the second read seat
            // once at most `READ_SUCCESSOR_LEAD_GROUPS` (4) banks remain in
            // this range (halfway through an 8-bank range, strictly above the
            // server's 3-group HELD preparation cap): in protocol 34 the Agent
            // sends its REQUEST immediately while this range finishes draining,
            // so the server smoothly pre-prepares the successor's opening
            // groups and streams them right behind this range's last cell.
            if staged.is_none()
                && first < self.cells
                && self.cells - first <= (READ_SUCCESSOR_LEAD_GROUPS * GROUP) as u64
            {
                *staged = self.try_stage();
            }
        }
        // Every bank is published. The Agent's closing ACK is queued before
        // the read returns and its seat is free.
        let started = Instant::now();
        let ended = port.end(seat, live);
        *waited = waited.saturating_add(crate::read_profile::elapsed_ns(started));
        ended.map_err(|fault| self.closed(fault, self.cells, slots))
    }
}
/// Reads `length` bytes at `offset` of `handle` into `banks`, one for each
/// 3 MiB of the range, in order: zero once every bank is published and the
/// request ended and is closed. While a multi-bank range finishes, `cache`
/// may pre-stage its contiguous successor on the second read seat and promote
/// it inline here once this range ends cleanly. EINVAL, before anything is
/// opened, for a range, banks or a pool that are not a read's. A refused
/// read returns the server's errno, with its request closed. ECANCELED when
/// the cache refuses a bank. Any other failure of the port, the Agent or the
/// cache is EIO, at the read's OPEN as under it: a lane whose link the Agent
/// lost fails a read that starts after the loss as it fails one that was open.
/// A request that cannot be opened on a port that goes on fails with its own
/// error: ENOBUFS with too few free slots, a failed ring's, or the port's
/// refusal of the request.
///
/// The caller reserved the distinct `banks`, and `cache` publishes into the
/// cache that the slots of `io.pool` belong to. A failed read published the
/// banks of the groups that became ready before it failed, and the caller
/// releases the others.
pub(crate) fn read<C: ReadState>(
    io: &Io,
    cache: &C,
    id: u64,
    handle: u64,
    offset: u64,
    length: usize,
    banks: &[u32],
) -> c_int {
    let mut cur_id = id;
    let mut cur_offset = offset;
    let mut cur_length = length;
    let mut cur_banks = [0_u32; RANGE_BANKS];
    if banks.len() > RANGE_BANKS {
        return libc::EINVAL;
    }
    let mut cur_bank_count = banks.len();
    cur_banks[..cur_bank_count].copy_from_slice(banks);
    let mut cur_slots = [0_u16; CELLS];

    let mut read = match Read::new(
        io,
        cache,
        cur_id,
        cur_offset,
        cur_length,
        &cur_banks[..cur_bank_count],
    ) {
        Ok(read) => read,
        Err(error) => return error,
    };
    let started = Instant::now();
    let seat = read.start(handle, &mut cur_slots[..read.cells as usize]);
    crate::read_profile::record_control(crate::read_profile::elapsed_ns(started));
    let mut seat = match seat {
        Ok(seat) => seat,
        Err(error) => return error,
    };
    let mut waited = 0;
    let mut staged: Option<Staged> = None;
    loop {
        let cells = read.cells as usize;
        match read.run(seat, &cur_slots[..cells], &mut waited, &mut staged) {
            Ok(()) => {
                crate::read_profile::record_dma_wait(std::mem::take(&mut waited));
                if let Some(next) = staged.take() {
                    if cache.promote_staged() {
                        cur_id = next.range.id;
                        cur_offset = next.range.offset;
                        cur_length = next.range.length as usize;
                        cur_bank_count = next.range.bank_count;
                        cur_banks[..cur_bank_count]
                            .copy_from_slice(&next.range.banks[..cur_bank_count]);
                        cur_slots[..next.cells].copy_from_slice(&next.slots[..next.cells]);
                        read = match Read::new(
                            io,
                            cache,
                            cur_id,
                            cur_offset,
                            cur_length,
                            &cur_banks[..cur_bank_count],
                        ) {
                            Ok(read) => read,
                            Err(code) => {
                                cancel_staged(
                                    io,
                                    cache,
                                    next.seat,
                                    &next.slots[..next.cells],
                                    false,
                                );
                                return code;
                            }
                        };
                        seat = next.seat;
                        continue;
                    }
                    cancel_staged(io, cache, next.seat, &next.slots[..next.cells], true);
                }
                return 0;
            }
            Err(code) => {
                if let Some(next) = staged.take() {
                    cancel_staged(io, cache, next.seat, &next.slots[..next.cells], true);
                }
                crate::read_profile::record_dma_wait(std::mem::take(&mut waited));
                return code;
            }
        }
    }
}

#[cfg(test)]
#[path = "port_read_tests.rs"]
mod tests;
