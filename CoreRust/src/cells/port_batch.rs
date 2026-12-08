//! One batch read over fixed-length cells, through the lane's port to the
//! Agent (port.rs), which owns the queue pair and runs the batch's cells on
//! it.
//!
//! A batch is one request of up to TLShareReadBatchMaximum entries, each a
//! range of up to a message's payload in a file. Its cells are the entries
//! in order, each from a new cell and in
//! ceil(length / TLShareCellPayloadBytes) cells, the sequence counting
//! cells across the batch. This engine takes a slot of the lane's pool for
//! every cell before it opens the request, and lists them with the OPEN, in
//! sequence order. The Agent lands each cell, checks its payload, hands it
//! over under its slot, where it landed in the slab of the lane's link,
//! and counts in the seat's `ready` the cells of the entries that are
//! whole and intact, in order. It sends the ACKs, asks again for a
//! pass with a bad payload, and gives up after the retries it allows: none
//! of that is seen here. The engine waits for the count entry by entry and
//! copies each entry that became ready to its caller's output. The entry is
//! then delivered: its bytes are final, while later cells are still to
//! land.
//!
//! Once every entry is delivered the engine waits for the request's end,
//! which the Agent says once its closing ACK is queued, and closes the
//! seat. The slots of the batch's cells are then the caller's, in sequence
//! order, for the cache to take with the batch's banks (`table`).
//!
//! The lane has two requests open at most, a batch on each read seat. Once
//! the server accepted this batch, which its first ready entry shows, and
//! at most SUCCESSOR_LEAD_BYTES of it are not ready, the engine offers its
//! caller to open the lane's next batch behind this one (`Successor`). The
//! server sends that batch's cells after this one's last, the Agent lands
//! them on the other seat whoever waits, and its owner finds them ready
//! (`progress`, `finish`).
//!
//! A batch the server refused, and one the Agent failed, are closed when
//! the port reports them: the seat is free, and the engine gives the
//! batch's slots back to the pool. So is a batch the port gave up when a
//! wait for it passed its deadline: the port cancelled it and goes on, and
//! the batch fails with EIO. A batch that ends in any other way gives
//! nothing back: a port that ended, a successor that could not be opened,
//! or an owner that never finished it. Its request may still be open, so
//! the Agent may still write its slots, and they go with the lane's region.
//! The caller keeps its banks reserved until then.
use super::{
    port::{Fault, Seat},
    port_io::Io,
};
use crate::{
    cache::TLRemoteReaderCacheBankCount,
    cell, parallel,
    protocol::{
        self, ReadBatchEntry, SUCCESSOR_LEAD_BYTES, TLSharePayloadBytes, TLShareReadBatchMaximum,
    },
    read_profile::{self, BatchPhases, elapsed_ns},
    read_trace,
};
use std::{
    ffi::c_int,
    mem,
    ops::Range,
    ptr,
    sync::atomic::{AtomicBool, Ordering::Relaxed},
    time::Instant,
};

const HEADER: usize = protocol::TLShareCellHeaderBytes as usize;
const BATCH: usize = TLShareReadBatchMaximum as usize;
/// The cells one entry's data takes at most.
const ENTRY: usize = (TLSharePayloadBytes / protocol::TLShareCellPayloadBytes) as usize;
/// The cells a batch's data takes at most: the slots a finished batch hands
/// to its caller.
pub(crate) const CELLS: usize = BATCH * ENTRY;
// A read seat lists a slot for every cell of a batch.
const _: () = assert!(CELLS <= crate::region::SEAT_SLOTS);

/// Where entry `index` of a batch of `entries` has its cells in the batch's
/// sequence, and so its slots in the `slots` of a finished batch: the table
/// of the entry's bank, in the order of its data, one slot for each
/// TLShareCellPayloadBytes and the last one the rest.
pub(crate) fn table(entries: &[ReadBatchEntry], index: usize) -> Range<usize> {
    let cells = |entry: &ReadBatchEntry| cell::cells(u64::from(entry.length)) as usize;
    let start: usize = entries[..index].iter().map(cells).sum();
    start..start + cells(&entries[index])
}

/// The errno of a batch the port reported ended: the server's for a
/// refusal, and EIO for a request the Agent failed, for one the port gave up
/// at a wait's deadline, and for a port that ended.
fn errno(fault: Fault) -> c_int {
    match fault {
        Fault::Refused(status) => status,
        Fault::Failed(_) => libc::EIO,
    }
}

struct Batch<'a> {
    io: &'a Io<'a>,
    id: u64,
    entries: &'a [ReadBatchEntry],
    /// Where each entry's cells end in the batch's sequence.
    ends: [u64; BATCH],
    /// Caller outputs, one for each entry; none for a batch that is only
    /// opened or looked at.
    outputs: &'a [*mut u8],
}
impl<'a> Batch<'a> {
    fn new(
        io: &'a Io<'a>,
        id: u64,
        entries: &'a [ReadBatchEntry],
        banks: &[u32],
        outputs: &'a [*mut u8],
    ) -> Result<Self, c_int> {
        if id == 0
            || entries.is_empty()
            || entries.len() > BATCH
            || banks.len() != entries.len()
            || (!outputs.is_empty() && outputs.len() != entries.len())
            || outputs.iter().any(|output| output.is_null())
            || !io.sound()
        {
            return Err(libc::EINVAL);
        }
        let mut ends = [0; BATCH];
        let mut total = 0;
        for (index, entry) in entries.iter().enumerate() {
            if entry.handle == 0
                || entry.length == 0
                || entry.length as u64 > TLSharePayloadBytes as u64
                || entry.offset > i64::MAX as u64 - entry.length as u64
                || banks[index] as u64 >= TLRemoteReaderCacheBankCount as u64
                || banks[..index].contains(&banks[index])
            {
                return Err(libc::EINVAL);
            }
            total += cell::cells(u64::from(entry.length));
            ends[index] = total;
        }
        Ok(Self {
            io,
            id,
            entries,
            ends,
            outputs,
        })
    }
    /// The first cell of entry `index`, or the batch's cell count for the
    /// entry past its last.
    fn start(&self, index: usize) -> u64 {
        index.checked_sub(1).map_or(0, |last| self.ends[last])
    }
    /// The batch's cells.
    fn total(&self) -> usize {
        self.start(self.entries.len()) as usize
    }
    /// The entries whose cells are all among the batch's first `ready`,
    /// given that those ahead of entry `from` are.
    fn whole(&self, from: usize, ready: u64) -> usize {
        let ends = &self.ends[from..self.entries.len()];
        from + ends.iter().take_while(|&&end| end <= ready).count()
    }
    /// The payload of the entries from `first` on.
    fn bytes(&self, first: usize) -> usize {
        self.entries[first..]
            .iter()
            .map(|entry| entry.length as usize)
            .sum()
    }
    /// Takes a slot for each cell of the batch into `slots` and opens the
    /// request with them: on an idle port, where it may ring the doorbell,
    /// or behind the lane's one open batch. ENOBUFS with too few free
    /// slots, else the ring's error or the port's, which is EIO for a port
    /// that ended (`Io::open`). A batch that did not open took no slot.
    fn open(&self, slots: &mut [u16]) -> Result<Seat, c_int> {
        read_trace::record(read_trace::REQUEST, self.id, self.entries.len() as u64);
        if !self.io.pool.take(slots) {
            return Err(libc::ENOBUFS);
        }
        let mut request = cell::Request {
            operation: protocol::TLShareCellOperationBatch,
            count: self.entries.len() as u32,
            ..cell::Request::default()
        };
        request.entries[..self.entries.len()].copy_from_slice(self.entries);
        let seat = self.io.open(self.id, &request, slots);
        if seat.is_err() {
            // The Agent was told of none of them.
            self.io.pool.give(slots);
        }
        seat
    }
    /// How many cells of the batch are ready, once at least `until` are:
    /// with no sleep when they already were.
    fn wait(&self, seat: Seat, until: u64, phases: &mut BatchPhases) -> Result<u64, Fault> {
        let started = Instant::now();
        let ready = self.io.port.wait(seat, until as u32, self.io.live);
        phases.receive_ns = phases.receive_ns.saturating_add(elapsed_ns(started));
        ready.map(u64::from)
    }
    /// Copies the batch's cells first..end, each from where the Agent
    /// handed it over, in the slab of the lane's link, to its place in its
    /// entry's output. The port counted every one of them ready. EPROTO
    /// for a cell the port has no place for, with the others copied: the
    /// Agent counted it ready and handed nothing over.
    ///
    /// # Safety
    /// As `read`: each output is lent for its entry's length.
    unsafe fn copy(
        &self,
        cells: Range<u64>,
        slots: &[u16],
        phases: &mut BatchPhases,
    ) -> Result<(), c_int> {
        if self.outputs.is_empty() || cells.is_empty() {
            return Ok(());
        }
        let missing = AtomicBool::new(false);
        let started = Instant::now();
        let first = self.whole(0, cells.start);
        let bytes = self.bytes(first) - self.bytes(self.whole(first, cells.end));
        let copy = |index: usize| {
            let sequence = cells.start + index as u64;
            let Some((entry, offset, bytes)) = cell::batch_cell(self.entries, sequence) else {
                return;
            };
            let Some(cell) = self.io.port.cell(slots[sequence as usize]) else {
                missing.store(true, Relaxed);
                return;
            };
            // SAFETY: the Agent counted this cell ready, so it handed the
            // cell over whole under the slot listed for its sequence, and
            // nothing writes it while the batch holds that slot: `bytes`
            // of payload follow the header. The place is within the entry,
            // whose output the caller lends for its length, disjoint from
            // the link's slab and from every other output.
            unsafe {
                ptr::copy_nonoverlapping(
                    cell.add(HEADER),
                    self.outputs[entry].add((offset - self.entries[entry].offset) as usize),
                    bytes as usize,
                );
            }
        };
        // One thread copies an entry's worth of cells. A thread for each
        // cell wakes up to sixteen for every megabyte and spreads the first
        // touch of each output over as many cores, which costs the reader
        // more than the copies gain.
        let count = (cells.end - cells.start) as usize;
        // SAFETY: distinct cells are in distinct slots and fill disjoint
        // ranges of the outputs.
        unsafe {
            parallel::apply(count.div_ceil(ENTRY), bytes, |chunk| {
                (chunk * ENTRY..count.min((chunk + 1) * ENTRY)).for_each(&copy)
            })
        };
        phases.miss_copy_ns = phases.miss_copy_ns.saturating_add(elapsed_ns(started));
        if missing.load(Relaxed) {
            return Err(libc::EPROTO);
        }
        Ok(())
    }
    /// Receives the open batch from what is ready of it to its end, and
    /// closes it. `slots` are the ones its OPEN listed. A batch the port
    /// reported ended gave them back, unless the port ended.
    ///
    /// # Safety
    /// As `read`.
    unsafe fn run(
        &self,
        seat: Seat,
        slots: &[u16],
        phases: &mut BatchPhases,
        successor: &mut dyn Successor,
        delivery: &mut dyn Delivery,
    ) -> Result<(), c_int> {
        let n = self.entries.len();
        // The port closed the request, or ended.
        let closed = |fault: Fault| {
            self.io.give(slots);
            errno(fault)
        };
        // The entries ahead of this one are delivered.
        let mut entry = 0;
        // What is ready so far, read with no sleep: the Agent landed the
        // cells of a batch opened behind another while that one's owner
        // waited.
        let mut ready = self.wait(seat, 0, phases).map_err(closed)?;
        loop {
            let whole = self.whole(entry, ready);
            // Nothing is opened behind this batch before the server
            // accepted it, which its first ready entry shows: the server
            // takes no REQUEST behind a batch it is about to refuse. The
            // offer comes ahead of the copy of what just became ready.
            if ready > 0 && self.bytes(whole) <= SUCCESSOR_LEAD_BYTES {
                successor.request(self.id, n - whole)?;
            }
            if entry < whole {
                // Later cells may still be landing: this copy overlaps
                // them. These entries' bytes are final.
                // SAFETY: the caller's outputs; the cells are ready.
                unsafe { self.copy(self.start(entry)..self.start(whole), slots, phases) }?;
                delivery.delivered(entry, whole);
                read_trace::record(read_trace::GROUP, self.id, entry as u64);
            }
            entry = whole;
            if entry == n {
                break;
            }
            ready = self.wait(seat, self.ends[entry], phases).map_err(closed)?;
        }
        // The last offer, for a batch that arrived while the last entries
        // were copied.
        successor.request(self.id, 0)?;
        let started = Instant::now();
        let ended = self.io.port.end(seat, self.io.live);
        phases.ack_ns = phases.ack_ns.saturating_add(elapsed_ns(started));
        ended.map_err(closed)?;
        read_trace::record(read_trace::ACK, self.id, self.total() as u64);
        Ok(())
    }
}

/// Reads one batch, from its OPEN to its end. The caller owns distinct
/// reserved banks through return, and after a failure until the lane's
/// region goes: this function frees no bank. On success `slots` holds the
/// slot of each of the batch's cells, by sequence, for the cache to take
/// with the banks (`table`), and the request is closed. A batch the server
/// refused or the Agent failed returned its slots to the pool; any other
/// failed batch's slots are never returned. After a failure an output may
/// hold intact bytes; only the entries `delivery` was told of hold their
/// final bytes.
///
/// EINVAL, before anything is opened, for entries, banks, outputs or a pool
/// that are not a batch's. ENOBUFS with too few free slots, and whatever
/// kept the request from opening: a failed ring's error, the port's refusal
/// of the request, or EIO for a port that ended. The server's errno for a
/// batch it refused. EIO for a batch the Agent failed and for a port that
/// ended. A successor's error.
///
/// `phases` counts what the Agent does for the batch: `verify_ns` and
/// `post_ns` stay zero, `control_ns` is the slots, the ring and the OPEN,
/// `receive_ns` the waits for ready cells, and `ack_ns` the wait for the
/// request's end behind the Agent's closing ACK.
///
/// # Safety
/// Each `outputs[i]` is lent for `entries[i].length` bytes through return,
/// disjoint from the slab and from every other output; every entry has one.
#[allow(clippy::too_many_arguments)]
pub(crate) unsafe fn read(
    io: &Io,
    id: u64,
    entries: &[ReadBatchEntry],
    banks: &[u32],
    slots: &mut [u16; CELLS],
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
        let batch = Batch::new(io, id, entries, banks, outputs)?;
        let slots = &mut slots[..batch.total()];
        let opened = Instant::now();
        let seat = batch.open(slots);
        let control_ns = elapsed_ns(opened);
        phases.control_ns = phases.control_ns.saturating_add(control_ns);
        read_profile::record_control(control_ns);
        // SAFETY: the caller's outputs outlive this synchronous batch.
        unsafe { batch.run(seat?, slots, phases, successor, delivery) }
    })();
    phases.engine_ns = phases.engine_ns.saturating_add(elapsed_ns(started));
    read_profile::record_dma_wait(phases.receive_ns - before_receive);
    result.err().unwrap_or(0)
}

/// A batch whose request is opened in one call and whose cells are received
/// in another. It owns the batch's identity, its seat on the port, the
/// slots its OPEN listed and bounded accounting: the port and the reserved
/// banks stay with its coordinator's work item. Dropping it closes no
/// request and returns no slot: a batch that is not finished needs the
/// lane's region to go.
pub(crate) struct Pending {
    pub(crate) id: u64,
    pub(crate) entries: Vec<ReadBatchEntry>,
    pub(crate) banks: [u32; BATCH],
    pub(crate) phases: BatchPhases,
    /// Its OPEN was tried, and the port may have refused to push it.
    pub(crate) sent: bool,
    /// The errno of the server's refusal (0: none), found by `progress`.
    /// Nothing more of the batch lands, and its owner reports it.
    pub(crate) refusal: c_int,
    /// Its seat, while the port has the request open.
    seat: Option<Seat>,
    /// The slot of each of its cells, by sequence, while its request is
    /// open.
    slots: Vec<u16>,
    /// The cells that were ready at the latest look.
    seen: u64,
}
impl Pending {
    /// A batch of `entries` into `banks`, as request `id`, not yet opened.
    pub(crate) fn new(id: u64, entries: Vec<ReadBatchEntry>, banks: [u32; BATCH]) -> Self {
        Self {
            id,
            entries,
            banks,
            phases: BatchPhases::default(),
            sent: false,
            refusal: 0,
            seat: None,
            slots: Vec::new(),
            seen: 0,
        }
    }
    /// Gives back the slots of a request the port closed.
    fn release(&mut self, io: &Io) {
        self.seat = None;
        io.give(&mem::take(&mut self.slots));
    }
}

/// The entries whose caller outputs hold their final bytes: the Agent
/// checked them and the engine copied them. Each entry is delivered once,
/// in order, and a delivered output is never written again, even when the
/// batch then fails.
pub(crate) trait Delivery {
    fn delivered(&mut self, first: usize, end: usize);
}
impl Delivery for () {
    fn delivered(&mut self, _: usize, _: usize) {}
}

/// The lane's next batch, opened while this one is in flight.
pub(crate) trait Successor {
    /// Called by a batch's owner only once the server accepted the batch
    /// `follows`, when the `remaining` entries of it that are not ready
    /// hold at most SUCCESSOR_LEAD_BYTES: with 0 once every entry is ready,
    /// and once more ahead of the wait for the batch's end. It may collect
    /// the lane's next batch and open it (`submit`). An error fails the
    /// batch `follows`, whose request stays open.
    fn request(&mut self, follows: u64, remaining: usize) -> Result<(), c_int>;
}
impl Successor for () {
    fn request(&mut self, _: u64, _: usize) -> Result<(), c_int> {
        Ok(())
    }
}

/// The banks of a pending batch's entries, or none for a batch with more
/// entries than banks, which its checks then refuse.
fn banks(banks: &[u32; BATCH], entries: usize) -> &[u32] {
    banks.get(..entries).unwrap_or(&[])
}

/// Validates one already-admitted batch, takes its slots and opens its
/// request: on an idle port, after the end of the batch before it, or
/// behind the lane's one open batch, which the server accepted. Only the
/// first may ring the doorbell. A batch that did not open took no slot; the
/// caller keeps this Pending and its banks either way.
pub(crate) fn submit(io: &Io, pending: &mut Pending) -> c_int {
    if pending.sent {
        return libc::EINVAL;
    }
    let started = Instant::now();
    pending.phases.requests = 1;
    pending.phases.miss_entries = pending.entries.len() as u64;
    let result = Batch::new(
        io,
        pending.id,
        &pending.entries,
        banks(&pending.banks, pending.entries.len()),
        &[],
    )
    .and_then(|batch| {
        pending.sent = true;
        let mut slots = vec![0; batch.total()];
        let seat = batch.open(&mut slots)?;
        Ok((seat, slots))
    });
    let elapsed = elapsed_ns(started);
    pending.phases.engine_ns += elapsed;
    pending.phases.control_ns += elapsed;
    read_profile::record_control(elapsed);
    match result {
        Ok((seat, slots)) => {
            pending.seat = Some(seat);
            pending.slots = slots;
            0
        }
        Err(error) => error,
    }
}

/// Looks once at an opened batch, and not at all once every cell of it was
/// ready: the look never waits, reads no payload and copies nothing. It
/// counts the entries that became ready since the look before. The server's
/// refusal of the batch is recorded for its owner, and this call succeeds:
/// the batch's own requests fail with it, not this owner's. Any other error
/// is the errno the Agent failed the batch with, or EIO for a port that
/// ended, whatever ended it, as the batch's waits report it. A batch the
/// port closed gave its slots back.
pub(crate) fn progress(io: &Io, pending: &mut Pending) -> c_int {
    if !pending.sent {
        return libc::EINVAL;
    }
    if pending.refusal != 0 {
        return 0;
    }
    let started = Instant::now();
    let result = (|| {
        let batch = Batch::new(
            io,
            pending.id,
            &pending.entries,
            banks(&pending.banks, pending.entries.len()),
            &[],
        )
        .map_err(Fault::Failed)?;
        let seat = pending.seat.ok_or(Fault::Failed(libc::EINVAL))?;
        if pending.seen == batch.total() as u64 {
            return Ok(());
        }
        pending.phases.early_polls += 1;
        let looked = Instant::now();
        let ready = io.port.look(seat);
        pending.phases.receive_ns += elapsed_ns(looked);
        // A port that ended fails a batch with EIO, at a look as in a wait.
        let ready = ready.map_err(|fault| match io.port.ended() {
            0 => fault,
            _ => Fault::Failed(libc::EIO),
        });
        let ready = u64::from(ready?);
        // The entries whose last cell this look found ready.
        let entries = batch.whole(0, ready) - batch.whole(0, pending.seen);
        pending.phases.early_retired_groups += entries as u64;
        pending.seen = ready;
        Ok(())
    })();
    let elapsed = elapsed_ns(started);
    pending.phases.early_ns += elapsed;
    pending.phases.engine_ns += elapsed;
    match result {
        Ok(()) => 0,
        Err(Fault::Refused(status)) => {
            pending.refusal = status;
            pending.release(io);
            0
        }
        Err(Fault::Failed(error)) => {
            pending.release(io);
            error
        }
    }
}

/// Receives an opened batch to its end, as its owner. Slots, outputs,
/// deliveries and errors follow read(): the cells that were ready before
/// this call are copied and delivered only in it. A batch whose refusal
/// `progress` recorded fails with it at once.
///
/// # Safety
/// As `read`.
pub(crate) unsafe fn finish(
    io: &Io,
    pending: &mut Pending,
    slots: &mut [u16; CELLS],
    outputs: &[*mut u8],
    successor: &mut dyn Successor,
    delivery: &mut dyn Delivery,
) -> c_int {
    if !pending.sent {
        return libc::EINVAL;
    }
    let started = Instant::now();
    let result = if pending.refusal != 0 {
        Err(pending.refusal)
    } else {
        Batch::new(
            io,
            pending.id,
            &pending.entries,
            banks(&pending.banks, pending.entries.len()),
            outputs,
        )
        .and_then(|batch| {
            // A batch that never opened, or that the port closed under a
            // look, has no seat.
            let seat = pending.seat.take().ok_or(libc::EIO)?;
            // The batch ends here, whatever its end: its slots are the
            // caller's, the pool's again, or gone with a port that ended.
            let listed = mem::take(&mut pending.slots);
            // SAFETY: the coordinator kept the banks and every output
            // across the handoff.
            unsafe { batch.run(seat, &listed, &mut pending.phases, successor, delivery) }?;
            slots[..listed.len()].copy_from_slice(&listed);
            Ok(())
        })
    };
    pending.phases.engine_ns += elapsed_ns(started);
    // Early looks were accumulated locally; publish their time exactly once
    // with the resumed batch, including a refused one.
    read_profile::record_dma_wait(pending.phases.receive_ns);
    result.err().unwrap_or(0)
}

#[cfg(test)]
#[path = "port_batch_tests.rs"]
mod tests;
