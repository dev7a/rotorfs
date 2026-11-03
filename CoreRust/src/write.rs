//! Server RDMA write transfers. Rust owns validation, ring/window sequencing,
//! draining and retries, and posts and polls the lane's queue pair and writes
//! the file itself; the Rust server retains the resources through completion
//! and DMA retirement. Window acknowledgements leave on the lane's downlink:
//! posting a window's receives is the only readiness a client sees. Message 0
//! is the write's table of file ranges; the data after it fills them in
//! order. Each receive is posted at its message's exact length.
use crate::{
    frame::DataHeader,
    ibv,
    protocol::{
        self, TLShareMaximumRetries, TLShareMaximumWriteBytes, TLShareMaximumWriteExtents,
        TLShareWindowMessages, WriteExtent,
    },
    queue::{self, Queue, Stop},
};
use errno::errno;
use std::{
    cell::RefCell,
    ffi::{c_int, c_void},
    mem::MaybeUninit,
    slice,
};

/// The most completions one poll of the lane's receive completion queue
/// takes. Rust posts and polls the lane's queue pair itself.
#[allow(non_upper_case_globals)]
pub(crate) const RotorFSWriteCompletionBatch: c_int = 16;
/// The most slots a share server lane's write ring holds.
#[allow(non_upper_case_globals)]
const RotorFSWriteMaximumDepth: c_int = 16;

const BATCH: usize = RotorFSWriteCompletionBatch as usize;
/// The write's acknowledgements to the client: one after each window but the
/// last, once the next window's receives are posted. The final result is the
/// caller's.
pub(crate) trait Downlink {
    fn window_ack(&mut self, id: u64, next: u64, status: c_int) -> Result<(), c_int>;
}
/// A lane's write resources, borrowed for a transfer: its queue pair, whose
/// receive CQ only the lane thread polls, and a ring of `depth` registered
/// slots. A receive wait ends once `stop` is requested, once `closed`, given
/// `channel`, reports the lane's TLS channel closed (an errno), once the
/// queue's fence is set, or after `timeout_seconds`. A stop, a closed
/// channel, a failed poll and an error completion fence the lane. The Rust
/// server retains descriptors, registered allocations and resources
/// throughout.
pub(crate) struct WriteContext {
    pub(crate) queue: Queue,
    pub(crate) stop: Stop,
    pub(crate) channel: *mut c_void,
    pub(crate) closed: unsafe extern "C" fn(*mut c_void) -> c_int,
    pub(crate) slab: *mut u8,
    pub(crate) slab_bytes: usize,
    pub(crate) message_bytes: u32,
    pub(crate) depth: u32,
    pub(crate) timeout_seconds: f64,
}
#[derive(Default)]
pub(crate) struct WriteResult {
    pub(crate) written: u64,
    pub(crate) retries: u64,
    pub(crate) status: c_int,
    pub(crate) transport_error: c_int,
}

struct Transfer<'a> {
    c: &'a WriteContext,
    fd: c_int,
    id: u64,
    /// The ranges the table names, and their first data offsets, once
    /// message 0 committed.
    table: RefCell<Option<(Vec<WriteExtent>, Vec<u64>)>>,
    count: usize,
    length: u64,
}
impl<'a> Transfer<'a> {
    /// # Safety
    /// The pointers obey WriteContext's borrow and DMA contract.
    unsafe fn new(
        c: *const WriteContext,
        fd: c_int,
        id: u64,
        count: usize,
        length: u64,
    ) -> Result<Self, c_int> {
        // SAFETY: caller supplies an aligned live record or null.
        let c = unsafe { c.as_ref() }.ok_or(libc::EINVAL)?;
        if c.slab.is_null()
            || c.depth == 0
            || c.depth as u64 > RotorFSWriteMaximumDepth as u64
            || (c.message_bytes as u64)
                < size_of::<protocol::TLShareDataHeader>() as u64
                    + protocol::TLSharePayloadBytes as u64
            || c.slab_bytes > isize::MAX as usize
            || c.slab_bytes / (c.message_bytes as usize) < c.depth as usize
            || !(1..=TLShareMaximumWriteExtents as usize).contains(&count)
            || length > TLShareMaximumWriteBytes as u64
        {
            return Err(libc::EINVAL);
        }
        Ok(Self {
            c,
            fd,
            id,
            table: RefCell::new(None),
            count,
            length,
        })
    }
    /// Message `sequence`'s payload bytes.
    fn payload_bytes(&self, sequence: u64) -> usize {
        protocol::write_payload(sequence, self.count, self.length)
    }
    /// Message `sequence`'s length on the wire, which its receive posts.
    fn message_bytes(&self, sequence: u64) -> u32 {
        (size_of::<protocol::TLShareDataHeader>() + self.payload_bytes(sequence)) as u32
    }
    fn cancelled(&self) -> bool {
        self.c.stop.requested()
    }
    /// A stopped transfer's error, which fences the lane.
    fn stopped(&self) -> c_int {
        self.c.queue.fence();
        libc::EINTR
    }
    // Called only after the slot's RECEIVE has completed, before it is reposted.
    fn payload(&self, sequence: u64, slot: u32) -> Result<&[u8], c_int> {
        let length = self.payload_bytes(sequence);
        if sequence >= protocol::write_messages(self.length) || slot >= self.c.depth {
            return Err(libc::EINVAL);
        }
        // SAFETY: checked slot bounds within the actual allocation. DMA has
        // completed for this slot, and it is not reposted while this slice lives.
        let bytes = unsafe {
            slice::from_raw_parts(
                self.c
                    .slab
                    .add(slot as usize * self.c.message_bytes as usize),
                self.c.message_bytes as usize,
            )
        };
        let header = DataHeader::decode(bytes).ok_or(libc::EBADMSG)?;
        if !header.matches(
            self.id,
            sequence,
            protocol::write_data_offset(sequence),
            length,
        ) {
            return Err(libc::EBADMSG);
        }
        let payload = &bytes[size_of::<protocol::TLShareDataHeader>()
            ..size_of::<protocol::TLShareDataHeader>() + length];
        // The table is always checked (client_write.rs).
        if !header.intact(payload) || (sequence == 0 && !header.checks_payload()) {
            return Err(libc::EBADMSG);
        }
        Ok(payload)
    }
    /// Commits message `sequence`: the table, or its data into the ranges
    /// it falls in. The data bytes written, and the error that stopped them.
    fn commit_message(&self, sequence: u64) -> (u64, c_int) {
        let payload = match self.payload(sequence, (sequence % self.c.depth as u64) as u32) {
            Ok(p) => p,
            Err(e) => return (0, e),
        };
        if sequence == 0 {
            // A table that passed its checksum but names no valid ranges is
            // the client's protocol error.
            let Some(extents) = protocol::write_extents(payload, self.count, self.length) else {
                return (0, libc::EPROTO);
            };
            let starts = extents
                .iter()
                .scan(0, |start, extent| {
                    let first = *start;
                    *start += extent.length;
                    Some(first)
                })
                .collect();
            *self.table.borrow_mut() = Some((extents, starts));
            return (0, 0);
        }
        let table = self.table.borrow();
        let Some((extents, starts)) = table.as_ref() else {
            return (0, libc::EPROTO);
        };
        let first = protocol::write_data_offset(sequence);
        let mut written = 0;
        while written < payload.len() {
            let at = first + written as u64;
            // The range holding data offset `at`: the last that starts at or
            // before it.
            let index = starts.partition_point(|&start| start <= at) - 1;
            let within = at - starts[index];
            let piece = (payload.len() - written).min((extents[index].length - within) as usize);
            // SAFETY: synchronous pwrite borrows only the completed payload;
            // no RECEIVE can target the slot before this function returns.
            let n = unsafe {
                libc::pwrite(
                    self.fd,
                    payload[written..].as_ptr().cast(),
                    piece,
                    (extents[index].offset + within) as libc::off_t,
                )
            };
            let error = if n < 0 { errno().0 } else { 0 };
            if n < 0 && error == libc::EINTR && !self.cancelled() {
                continue;
            }
            if n < 0 {
                return (written as u64, nonzero(error));
            }
            if n == 0 || n as usize > piece {
                return (written as u64, libc::EIO);
            }
            written += n as usize;
        }
        (written as u64, 0)
    }
    fn post_window(&self, first: u64, end: u64) -> Result<u64, c_int> {
        let posted = end.min(first + self.c.depth as u64);
        for sequence in first..posted {
            // SAFETY: this slot's previous receive/commit is finished. Posting
            // lends the slot exclusively to DMA until a validated completion.
            unsafe {
                self.c
                    .queue
                    .post_ring_receive(sequence, self.c.depth, self.message_bytes(sequence))
            }?;
        }
        Ok(posted)
    }
    /// One poll of the receive CQ after another until one finds completions,
    /// at most RotorFSWriteCompletionBatch: EINTR once stop is requested,
    /// which every poll checks first, and, after every 1024 polls that find
    /// nothing, ENOTCONN once the lane is fenced, the lane's closed channel's
    /// errno or ETIMEDOUT at `deadline`; EIO for a failed poll. Only batches,
    /// the records the poll filled, reach the transfer's checks.
    fn poll<'r>(
        &self,
        records: &'r mut [MaybeUninit<ibv::ibv_wc>; BATCH],
        deadline: f64,
    ) -> Result<&'r [MaybeUninit<ibv::ibv_wc>], c_int> {
        let mut empty = 0;
        loop {
            if self.cancelled() {
                return Err(self.stopped());
            }
            // SAFETY: the lane thread is its receive CQ's only consumer, and
            // `records` has room for BATCH records.
            let found = unsafe {
                ibv::poll_cq(
                    self.c.queue.receive,
                    BATCH as c_int,
                    records.as_mut_ptr().cast(),
                )
            };
            if found < 0 || found as usize > BATCH {
                self.c.queue.fence();
                return Err(libc::EIO);
            }
            if found > 0 {
                return Ok(&records[..found as usize]);
            }
            empty += 1;
            if empty >= queue::CHECK_POLLS {
                empty = 0;
                if self.c.queue.fenced() {
                    return Err(libc::ENOTCONN);
                }
                // SAFETY: the lane's channel, live through the transfer; the
                // check consumes nothing.
                let closed = unsafe { (self.c.closed)(self.c.channel) };
                if closed != 0 {
                    self.c.queue.fence();
                    return Err(closed);
                }
                if queue::monotonic() >= deadline {
                    return Err(libc::ETIMEDOUT);
                }
            }
        }
    }
    fn wait(
        &self,
        arrivals: &mut [Option<u64>; RotorFSWriteMaximumDepth as usize],
        sequence: u64,
        posted: u64,
    ) -> Result<(), c_int> {
        let slot = (sequence % self.c.depth as u64) as usize;
        let deadline = queue::monotonic() + self.c.timeout_seconds;
        let mut completions = [const { MaybeUninit::<ibv::ibv_wc>::uninit() }; BATCH];
        loop {
            if arrivals[slot] == Some(sequence) {
                arrivals[slot] = None;
                return Ok(());
            }
            if self.cancelled() {
                return Err(self.stopped());
            }
            for record in self.poll(&mut completions, deadline)? {
                let record = record.as_ptr();
                // SAFETY: every returned record has its status.
                if unsafe { (*record).status } != ibv::IBV_WC_SUCCESS {
                    self.c.queue.fence();
                    return Err(libc::EIO);
                }
                // SAFETY: a successful record defines its opcode.
                if unsafe { (*record).opcode } & ibv::IBV_WC_RECV == 0 {
                    return Err(libc::EIO);
                }
                // SAFETY: a successful receive defines its work ID and length.
                let (arrived, bytes) = unsafe { ((*record).wr_id, (*record).byte_len) };
                let slot = (arrived % self.c.depth as u64) as usize;
                if arrived < sequence
                    || arrived >= posted
                    || bytes != self.message_bytes(arrived)
                    || arrivals[slot].is_some()
                {
                    return Err(libc::EIO);
                }
                arrivals[slot] = Some(arrived);
            }
        }
    }
    /// Lends the slot of consumed message `current` to message
    /// `current + depth` when that is still inside the window.
    fn repost(&self, current: u64, end: u64, posted: &mut u64) -> Result<(), c_int> {
        let next = current + self.c.depth as u64;
        if next < end {
            // SAFETY: this slot's completion was consumed and all Rust
            // references expired; lend it for the next ring message.
            unsafe {
                self.c
                    .queue
                    .post_ring_receive(next, self.c.depth, self.message_bytes(next))
            }?;
            *posted = next + 1;
        }
        Ok(())
    }
    fn valid_timeout(&self) -> Result<(), c_int> {
        if !self.c.timeout_seconds.is_finite() || self.c.timeout_seconds <= 0.0 {
            return Err(libc::EINVAL);
        }
        Ok(())
    }
    fn run(&self, result: &mut WriteResult, downlink: &mut dyn Downlink) -> Result<(), c_int> {
        self.valid_timeout()?;
        let messages = protocol::write_messages(self.length);
        let mut end = messages.min(TLShareWindowMessages as u64);
        // The client sent its first messages behind the WRITE frame; the
        // Thunderbolt hold keeps them until these receives exist.
        let mut posted = self.post_window(0, end)?;
        let mut sequence = 0;
        let mut consecutive = 0;
        let mut arrivals = [None; RotorFSWriteMaximumDepth as usize];
        while sequence < messages {
            let mut bad = None;
            for current in sequence..end {
                self.wait(&mut arrivals, current, posted)?;
                if bad.is_none() && result.status == 0 {
                    let (written, error) = self.commit_message(current);
                    if error == libc::EBADMSG && written == 0 {
                        bad = Some(current);
                    } else {
                        result.written += written;
                        result.status = error;
                    }
                }
                // Drain the entire in-flight window even after a bad CRC or a
                // partial file error: every receive is consumed before the
                // caller's final frame or the next acknowledgement.
                self.repost(current, end, &mut posted)?;
            }
            // A file error, or a retry budget spent, ends the write without
            // an acknowledgement: the caller's final frame carries it.
            if result.status != 0 {
                break;
            }
            if let Some(bad) = bad {
                if consecutive >= TLShareMaximumRetries as u64 {
                    result.status = libc::EBADMSG;
                    break;
                }
                consecutive += 1;
                result.retries += 1;
                arrivals.fill(None);
                posted = self.post_window(bad, end)?;
                downlink.window_ack(self.id, bad, libc::EBADMSG)?;
                sequence = bad;
                continue;
            }
            consecutive = 0;
            sequence = end;
            if sequence < messages {
                end = sequence + (messages - sequence).min(TLShareWindowMessages as u64);
                posted = self.post_window(sequence, end)?;
                downlink.window_ack(self.id, sequence, 0)?;
            }
        }
        Ok(())
    }
    /// Receives and discards a refused write's first window: the messages the
    /// client sends before it can see the refusal. Nothing is committed.
    fn absorb(&self) -> Result<(), c_int> {
        self.valid_timeout()?;
        let end = protocol::write_messages(self.length).min(TLShareWindowMessages as u64);
        let mut posted = self.post_window(0, end)?;
        let mut arrivals = [None; RotorFSWriteMaximumDepth as usize];
        for current in 0..end {
            self.wait(&mut arrivals, current, posted)?;
            self.repost(current, end, &mut posted)?;
        }
        Ok(())
    }
}
fn nonzero(error: c_int) -> c_int {
    if error == 0 { libc::EIO } else { error }
}
/// Complete transfer of a write whose table names `count` ranges and whose
/// data is `length` bytes: window acknowledgements leave through `downlink`,
/// and the caller answers with the final frame, whose written bytes are the
/// data committed. The caller owns registered buffers through DMA retirement
/// after any failure.
pub(crate) unsafe fn receive(
    c: &WriteContext,
    fd: c_int,
    id: u64,
    count: usize,
    length: u64,
    downlink: &mut dyn Downlink,
) -> WriteResult {
    let mut result = WriteResult::default();
    // SAFETY: the caller keeps the context's contract (WriteContext).
    result.transport_error = unsafe { Transfer::new(c, fd, id, count, length) }
        .and_then(|t| t.run(&mut result, downlink))
        .err()
        .unwrap_or(0);
    result
}
/// Drains a refused write's first window before the caller reposts its
/// uplink receive and answers.
pub(crate) unsafe fn absorb(
    c: &WriteContext,
    id: u64,
    count: usize,
    length: u64,
) -> Result<(), c_int> {
    // SAFETY: as in receive; no descriptor is read or written.
    unsafe { Transfer::new(c, -1, id, count, length) }?.absorb()
}

#[cfg(test)]
#[path = "write_tests.rs"]
mod tests;
