//! The server's write over cells against a scripted client, on the rig of
//! the lane's own tests (server_tests.rs): the lane is one end of a made-up
//! wire and the client a second link on the other, and one thread runs
//! both. The client's writer acts once per turn of the lane: it sends the
//! table and the data a window at a time, as a client does, and takes each
//! ACK, which names the window to send next or the cell to send again. The
//! file is a real one, whose pwritevs a hook (file_hooks.rs) records and
//! can interrupt, shorten and fail; the wire's tap damages the payloads a
//! test names.
use super::*;
use crate::{
    big_endian::{put_u32, put_u64, u32_at, u64_at},
    cell,
    cells::server::tests::{
        CHANNEL, IDLE, Rig, When, connected, opens, received, script, sends, unstaged, world,
    },
    file_hooks::{self, Call},
    ibv::fake::Fate,
};
use errno::{Errno, set_errno};
use std::{
    cell::RefCell,
    fs::File,
    os::unix::{fs::FileExt, io::AsRawFd},
    sync::{
        Arc, LazyLock, Mutex, PoisonError,
        atomic::{AtomicU64, Ordering},
    },
};

const HEADER: usize = protocol::TLShareCellHeaderBytes as usize;
const RECEIVES: usize = protocol::TLShareCellReceiveDepth as usize;
const DATA: u32 = protocol::TLShareCellKindData;
const ACK: u32 = protocol::TLShareCellKindAck;
const FINAL: u32 = protocol::TLShareCellKindFinal;
const CHECKED: u32 = protocol::TLShareCellPayloadChecked as u32;
const REFUSED: u32 = protocol::TLShareCellRefused as u32;
const BAD: u32 = libc::EBADMSG as u32;
const CANCELLED: u32 = libc::ECANCELED as u32;
/// A full cell's payload.
const FULL: u64 = PAYLOAD as u64;
const MIB: u64 = protocol::TLSharePayloadBytes as u64;
/// Where a write of one range starts in the file.
const OFFSET: u64 = 17;

fn range(offset: u64, length: u64) -> WriteExtent {
    WriteExtent { offset, length }
}
/// The bytes at `position` of a write's data. The pattern repeats every
/// 251 * 256 bytes, which no cell's length divides, so any range up to a
/// cell is one slice of a run computed once.
fn patterned(position: u64, length: usize) -> &'static [u8] {
    const PERIOD: u64 = 251 * 256;
    static RUN: LazyLock<Vec<u8>> = LazyLock::new(|| {
        (0..PERIOD + FULL)
            .map(|i| (i * 37 + i / 251) as u8)
            .collect()
    });
    let at = (position % PERIOD) as usize;
    &RUN[at..at + length]
}
/// A write's response record as the server builds it: its status, its
/// request and the bytes it wrote.
fn response(id: u64, status: c_int, written: u64) -> [u8; RESPONSE] {
    let mut record = [0; RESPONSE];
    put_u32(&mut record, 0, protocol::TLShareResponseMagic as u32);
    put_u32(&mut record, 4, protocol::TLShareProtocolVersion as u32);
    put_u32(
        &mut record,
        offset_of!(protocol::TLShareResponseWire, status),
        status as u32,
    );
    put_u64(
        &mut record,
        offset_of!(protocol::TLShareResponseWire, requestID),
        id,
    );
    put_u64(
        &mut record,
        offset_of!(protocol::TLShareResponseWire, bytesTransferred),
        written,
    );
    record
}

/// What the pwritevs of one fixture's file do, and what they were.
#[derive(Default)]
struct Writes {
    /// The file offset of each pwritev, and the bytes each of its vectors
    /// names.
    calls: Vec<(u64, Vec<usize>)>,
    /// The pwritev of this count fails (0: none) with this errno.
    fail: usize,
    error: c_int,
    /// Each pwritev writes at most this many bytes (0: all it names).
    short: usize,
    /// The next pwritev is interrupted, and the lane stops with it.
    interrupt: bool,
    stops: bool,
    /// What every pwritev returns, in place of writing.
    answer: Option<isize>,
}
/// One pwritev of a fixture's file.
fn gather(
    writes: &Mutex<Writes>,
    fd: c_int,
    vectors: *const libc::iovec,
    count: c_int,
    offset: u64,
) -> isize {
    // SAFETY: the engine lends `count` vectors, and the bytes each names,
    // for the call.
    let vectors = unsafe { slice::from_raw_parts(vectors, count as usize) };
    let mut writes = writes.lock().unwrap_or_else(PoisonError::into_inner);
    let lengths: Vec<_> = vectors.iter().map(|vector| vector.iov_len).collect();
    let named: usize = lengths.iter().sum();
    writes.calls.push((offset, lengths));
    if std::mem::take(&mut writes.interrupt) {
        if writes.stops {
            world(|w| w.stopped = true);
        }
        set_errno(Errno(libc::EINTR));
        return -1;
    }
    if writes.calls.len() == writes.fail {
        set_errno(Errno(writes.error));
        return -1;
    }
    if let Some(answer) = writes.answer {
        return answer;
    }
    if writes.short == 0 {
        // SAFETY: the engine's own vectors, written past this binary's hook
        // to the fixture's own file.
        let written = unsafe { file_hooks::system_pwritev(fd, vectors.as_ptr(), count, offset) };
        assert_eq!(written, named as isize);
        return written;
    }
    // A short write: the first bytes the vectors name.
    let wanted = named.min(writes.short);
    let mut bytes = Vec::with_capacity(wanted);
    for vector in vectors {
        let part = vector.iov_len.min(wanted - bytes.len());
        // SAFETY: as above.
        bytes.extend_from_slice(unsafe { slice::from_raw_parts(vector.iov_base.cast(), part) });
    }
    // SAFETY: the gathered bytes, written past the hook as above.
    let written = unsafe { file_hooks::system_pwrite(fd, bytes.as_ptr(), wanted, offset) };
    assert_eq!(written, wanted as isize);
    written
}

/// The scripted client's side of one write.
struct Writer {
    id: u64,
    /// The request's count and length, and the table it sends as cell 0.
    count: usize,
    length: u64,
    table: Vec<u8>,
    /// The write's cells, and the window being sent: the next cell and the
    /// window's end.
    cells: u64,
    next: u64,
    end: u64,
    /// It sends no cell from this one on.
    until: u64,
    /// It gives the write up once it sent the cells before `until`: it
    /// sends the CANCEL behind them.
    cancel: bool,
    cancelled: bool,
    /// The FINALs that landed after it gave the write up.
    finals: Vec<cell::Header>,
    /// The data cells it sends checked whatever the rule draws.
    checked: Vec<u64>,
    /// Every cell's sequence, as it was sent, and the ACKs that landed.
    sent: Vec<u64>,
    acks: Vec<(u64, u32)>,
}
thread_local! {
    static WRITER: RefCell<Option<Writer>> = const { RefCell::new(None) };
}
impl Writer {
    /// One cell that landed: the ACK of the window it sent whole, which
    /// names the next window or the cell to send again.
    fn land(&mut self, header: cell::Header) {
        if self.cancelled {
            // The server sends nothing of a write behind its FINAL.
            assert_eq!((header.channel, header.request), (CHANNEL, self.id));
            assert!(self.finals.is_empty(), "a cell behind the write's FINAL");
            if header.kind == FINAL {
                self.finals.push(header);
            }
            return;
        }
        assert_eq!(
            (header.kind, header.channel, header.request),
            (ACK, CHANNEL, self.id)
        );
        assert_eq!(self.next, self.end, "an ACK before its window's last cell");
        self.acks.push((header.sequence, header.status));
        if header.status == 0 {
            assert_eq!(header.sequence, self.end);
            assert!(self.end < self.cells, "the last window has no ACK");
            self.end = self.cells.min(self.end + WINDOW);
        } else {
            assert!(header.status == BAD && header.sequence < self.end);
            self.next = header.sequence;
        }
    }
    /// Sends the rest of the window.
    fn send(&mut self) {
        let end = self.end.min(self.until);
        if self.next >= end {
            if self.cancel && self.next == self.until && !self.cancelled {
                self.cancelled = true;
                sends(|c| c.cancel(self.id));
            }
            return;
        }
        sends(|c| {
            for sequence in self.next..end {
                let (offset, bytes) = cell::write_cell(self.count, self.length, sequence).unwrap();
                if sequence == 0 {
                    c.data(self.id, 0, 0, &self.table, true);
                } else {
                    let payload = patterned(offset, bytes as usize);
                    let always = self.checked.contains(&sequence);
                    c.data(self.id, sequence, offset, payload, always);
                }
                self.sent.push(sequence);
            }
        });
        self.next = end;
    }
}
/// The client's act at each turn of the lane, while a writer is set.
fn pump() {
    let more = WRITER.with_borrow_mut(|writer| {
        let Some(writer) = writer else {
            return false;
        };
        for (header, _) in received() {
            writer.land(header);
        }
        writer.send();
        true
    });
    if more {
        script(When::Turn(0), pump);
    }
}
/// Damages on the wire one payload byte of the client's DATA cell
/// `sequence`, the first `times` times it is sent, for each pair.
fn damages(rig: &Rig, plan: &[(u64, u32)]) {
    let mut plan = plan.to_vec();
    rig.wire.tap(move |end, bytes| {
        if end == 0 && u32_at(bytes, 8) == DATA {
            let (sequence, payload) = (u64_at(bytes, 24), u32_at(bytes, 40) as usize);
            if let Some(entry) = plan
                .iter_mut()
                .find(|entry| entry.0 == sequence && entry.1 != 0)
            {
                entry.1 -= 1;
                bytes[HEADER + payload / 2] ^= 0x40;
            }
        }
        Fate::Deliver
    });
}

/// One file, and what its pwritevs do.
struct Fixture {
    /// Removed before the file closes: the hook claims its descriptor.
    _hook: file_hooks::Installed,
    file: File,
    writes: Arc<Mutex<Writes>>,
}
impl Fixture {
    fn new() -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let path = std::env::temp_dir().join(format!(
            "rotorfs-cells-write-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        // A run killed before the remove below leaves the name, and a later
        // process may have its ID: such a file goes first.
        let _ = std::fs::remove_file(&path);
        let file = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .open(&path)
            .unwrap();
        std::fs::remove_file(path).unwrap();
        let fd = file.as_raw_fd();
        let writes = Arc::new(Mutex::new(Writes::default()));
        let hooked = Arc::clone(&writes);
        let hook = file_hooks::install(move |call| match *call {
            Call::Gather {
                fd: of,
                vectors,
                count,
                offset,
            } if of == fd => Some(gather(&hooked, of, vectors, count, offset)),
            _ => None,
        });
        Self {
            _hook: hook,
            file,
            writes,
        }
    }
    fn writes<R>(&self, call: impl FnOnce(&mut Writes) -> R) -> R {
        call(&mut self.writes.lock().unwrap_or_else(PoisonError::into_inner))
    }
    /// The pwritevs since the last call.
    fn calls(&self) -> Vec<(u64, Vec<usize>)> {
        self.writes(|w| std::mem::take(&mut w.calls))
    }
    /// The client opens a write of `length` data bytes as `id`, with
    /// `table` as its table, and sends it as `set` changes its writer; the
    /// server receives it into the file. The result, and the writer as the
    /// write left it.
    fn write(
        &self,
        lane: &mut Lane<'_>,
        id: u64,
        table: &[WriteExtent],
        length: u64,
        set: impl FnOnce(&mut Writer),
    ) -> (WriteResult, Writer) {
        let request = cell::Request {
            operation: protocol::TLShareCellOperationWrite,
            count: table.len() as u32,
            handle: 1,
            length,
            ..cell::Request::default()
        };
        opens(lane, id, &request);
        let mut bytes = vec![0; table.len() * size_of::<protocol::TLShareWriteExtentWire>()];
        protocol::encode_write_extents(table, &mut bytes);
        let cells = 1 + cell::cells(length);
        let mut writer = Writer {
            id,
            count: table.len(),
            length,
            table: bytes,
            cells,
            next: 0,
            end: cells.min(1 + WINDOW),
            until: u64::MAX,
            cancel: false,
            cancelled: false,
            finals: Vec::new(),
            checked: Vec::new(),
            sent: Vec::new(),
            acks: Vec::new(),
        };
        set(&mut writer);
        WRITER.set(Some(writer));
        script(When::Turn(0), pump);
        let result = receive(lane, self.file.as_raw_fd(), id, table.len(), length);
        (result, WRITER.take().unwrap())
    }
    /// A write of `length` bytes into one range at OFFSET.
    fn simple(
        &self,
        lane: &mut Lane<'_>,
        id: u64,
        length: u64,
        set: impl FnOnce(&mut Writer),
    ) -> (WriteResult, Writer) {
        self.write(lane, id, &[range(OFFSET, length)], length, set)
    }
    /// The file holds the first `written` data bytes in the table's ranges,
    /// and ends where they reach.
    fn verify(&self, table: &[WriteExtent], written: u64) {
        assert_eq!(
            self.file.metadata().unwrap().len(),
            protocol::write_extents_reach(table, written)
        );
        let mut start = 0;
        for extent in protocol::write_extents_part(table, 0, written) {
            let mut bytes = vec![0; extent.length as usize];
            self.file.read_exact_at(&mut bytes, extent.offset).unwrap();
            for (index, part) in bytes.chunks(PAYLOAD).enumerate() {
                let position = start + (index * PAYLOAD) as u64;
                assert!(part == patterned(position, part.len()), "at {position}");
            }
            start += extent.length;
        }
    }
}
/// The pwritevs of a write of `length` bytes into one range at OFFSET, for
/// each span of data cells it commits, first to last: one per run of 16
/// cells, cut where the span starts or ends inside a run.
fn runs(length: u64, spans: &[(u64, u64)]) -> Vec<(u64, Vec<usize>)> {
    let mut calls = Vec::new();
    for &(first, last) in spans {
        let mut cell = first;
        while cell <= last {
            let end = last.min(cell.next_multiple_of(RUN as u64));
            let lengths = (cell..=end)
                .map(|sequence| cell::write_cell(1, length, sequence).unwrap().1 as usize)
                .collect();
            calls.push((OFFSET + (cell - 1) * FULL, lengths));
            cell = end + 1;
        }
    }
    calls
}
/// The lane holds nothing of a write: its receives are posted, every
/// other slot of its pool is free, and so is every slot of its staging.
fn idle(lane: &Lane<'_>, rig: &Rig) {
    assert_eq!((rig.receives(), lane.pool().free()), (RECEIVES, IDLE));
    assert_eq!(unstaged(lane), STAGED);
}
/// Turns both ends until the client has sent everything it queued, and the
/// lane, which hands out no event, has taken it. The cells that landed at
/// the client.
fn drained(lane: &mut Lane<'_>) -> Vec<(cell::Header, Vec<u8>)> {
    let mut cells = Vec::new();
    for _ in 0..64 {
        cells.extend(received());
        assert_eq!(lane.poll(), Ok(None));
    }
    cells
}
/// The one cell in `cells` is the FINAL of write `id` with `response`, and
/// says Refused when `refused`.
fn finals(cells: &[(cell::Header, Vec<u8>)], id: u64, refused: bool, response: &[u8; RESPONSE]) {
    assert_eq!(cells.len(), 1);
    let (header, payload) = &cells[0];
    let status = u32_at(response, offset_of!(protocol::TLShareResponseWire, status));
    assert_eq!(
        (
            header.kind,
            header.channel,
            header.request,
            header.sequence,
            header.offset,
            header.status,
            header.flags
        ),
        (
            FINAL,
            CHANNEL,
            id,
            0,
            0,
            status,
            if refused { CHECKED | REFUSED } else { CHECKED }
        )
    );
    assert!(header.intact(payload, crate::crc::checksum));
    assert_eq!(payload[..], response[..]);
}

/// A write of one cell of data: the table, one cell, one pwritev, no ACK.
/// The FINAL carries the caller's response record and its status, and
/// closes the write.
#[test]
fn one_cell_of_data_is_one_pwritev_and_the_final_carries_the_response() {
    connected(0.001, |lane, rig| {
        let f = Fixture::new();
        let length = 4096 + 17;
        let (result, writer) = f.simple(lane, 7, length, |_| {});
        assert_eq!(
            result,
            WriteResult {
                written: length,
                ..WriteResult::default()
            }
        );
        assert_eq!(writer.sent, [0, 1]);
        assert!(writer.acks.is_empty());
        assert_eq!(f.calls(), [(OFFSET, vec![length as usize])]);
        f.verify(&[range(OFFSET, length)], length);
        // The write is the caller's to answer, and holds no slot.
        assert!(lane.open(7));
        idle(lane, rig);
        let record = response(7, 0, result.written);
        assert_eq!(finish(lane, 7, false, &record), Ok(()));
        assert!(!lane.open(7));
        assert_eq!((lane.in_flight(), lane.unsent()), (0, 0));
        let cells = received();
        finals(&cells, 7, false, &record);
        // The client reads the result from the record.
        let payload = &cells[0].1;
        assert_eq!(
            (
                u32_at(payload, 8),
                u64_at(payload, 16),
                u64_at(
                    payload,
                    offset_of!(protocol::TLShareResponseWire, bytesTransferred)
                )
            ),
            (0, 7, length)
        );
        idle(lane, rig);
        // A second FINAL has no open request.
        assert_eq!(finish(lane, 7, false, &record), Err(libc::EINVAL));
    });
}

/// Data arrives in windows of 192 cells, the table with the first, and each
/// window but the last ends in an ACK with the next cell. Each megabyte is
/// one pwritev of its 16 cells, straight from their slots.
#[test]
fn windows_end_in_an_ack_and_runs_in_one_pwritev() {
    for data in [16, 17, 192, 193, 390] {
        connected(0.001, |lane, rig| {
            let f = Fixture::new();
            let length = data * FULL - 113;
            let (result, writer) = f.simple(lane, 7, length, |_| {});
            assert_eq!(
                result,
                WriteResult {
                    written: length,
                    ..WriteResult::default()
                },
                "{data} cells"
            );
            let sent: Vec<_> = (0..=data).collect();
            assert_eq!(writer.sent, sent);
            let acks: Vec<_> = (1..)
                .map(|window| (1 + window * WINDOW, 0))
                .take_while(|&(next, _)| next <= data)
                .collect();
            assert_eq!(writer.acks, acks, "{data} cells");
            let calls = f.calls();
            assert_eq!(calls.len() as u64, length.div_ceil(MIB));
            assert_eq!(calls, runs(length, &[(1, data)]));
            f.verify(&[range(OFFSET, length)], length);
            idle(lane, rig);
        });
    }
    // An interrupted pwritev is made again, and a short one is continued
    // from where it stopped.
    for data in [17, 193] {
        connected(0.001, |lane, rig| {
            let f = Fixture::new();
            f.writes(|w| {
                w.interrupt = true;
                w.short = PAYLOAD + 1;
            });
            let length = data * FULL - 113;
            let (result, writer) = f.simple(lane, 7, length, |_| {});
            assert_eq!(
                result,
                WriteResult {
                    written: length,
                    ..WriteResult::default()
                }
            );
            assert_eq!(writer.acks.len() as u64, (data - 1) / WINDOW);
            let calls = f.calls();
            // The interrupted call names the first run whole, and so does
            // the one made again; each later one starts where the last
            // stopped.
            assert_eq!(calls[0], calls[1]);
            assert_eq!(calls[2].0, OFFSET + FULL + 1);
            assert_eq!(calls[2].1[0], PAYLOAD - 1);
            let full = length / MIB * RUN as u64;
            assert_eq!(
                calls.len() as u64,
                1 + full + (length % MIB).div_ceil(FULL + 1)
            );
            f.verify(&[range(OFFSET, length)], length);
            idle(lane, rig);
        });
    }
}

/// The data fills the table's ranges in order: out of file order, and
/// across cells and runs. A run that crosses a range's end is split there,
/// each piece one pwritev at its own file offset. Ranges that overlap make
/// an invalid table.
#[test]
fn data_fills_scattered_ranges_in_table_order() {
    let table = [
        range(9 * MIB, 4096),
        range(100, MIB - 4117),
        range(3 * MIB + 5, MIB + 20),
        range(7 * MIB, 1),
    ];
    let length: u64 = table.iter().map(|extent| extent.length).sum();
    assert_eq!(length, 2 * MIB);
    connected(0.001, |lane, rig| {
        let f = Fixture::new();
        let (result, writer) = f.write(lane, 7, &table, length, |_| {});
        assert_eq!(
            result,
            WriteResult {
                written: length,
                ..WriteResult::default()
            }
        );
        assert_eq!(writer.sent.len(), 33);
        // The first run holds the first two ranges and 21 bytes of the
        // third, the second the rest of the third and the fourth.
        let mut second = vec![PAYLOAD; RUN];
        second[0] = PAYLOAD - 4096;
        second[RUN - 1] = PAYLOAD - 21;
        let mut fourth = vec![PAYLOAD; RUN];
        fourth[RUN - 1] = PAYLOAD - 1;
        assert_eq!(
            f.calls(),
            [
                (9 * MIB, vec![4096]),
                (100, second),
                (3 * MIB + 5, vec![21]),
                (3 * MIB + 26, fourth),
                (7 * MIB, vec![1]),
            ]
        );
        f.verify(&table, length);
        idle(lane, rig);
    });
    // A short write inside a piece goes on within its range.
    connected(0.001, |lane, _| {
        let f = Fixture::new();
        f.writes(|w| w.short = 3 * PAYLOAD + 7);
        let (result, _) = f.write(lane, 7, &table, length, |_| {});
        assert_eq!((result.status, result.written), (0, length));
        f.verify(&table, length);
    });
    connected(0.001, |lane, _| {
        let f = Fixture::new();
        let table = [range(OFFSET + 2048, 4096), range(OFFSET, 4096)];
        let (result, _) = f.write(lane, 7, &table, 8192, |_| {});
        assert_eq!(
            result,
            WriteResult {
                status: libc::EPROTO,
                ..WriteResult::default()
            }
        );
        assert!(f.calls().is_empty());
    });
}

/// A table that passed its check and whose ranges cannot be the write's is
/// the client's protocol error: nothing is written, no ACK is sent, and the
/// FINAL carries EPROTO.
#[test]
fn a_write_needs_a_valid_table() {
    let length = 2 * MIB + 1;
    let tables = [
        // Lengths that miss the request's by a byte, each way.
        vec![range(OFFSET, length - 1)],
        vec![range(OFFSET, length + 1)],
        // An empty range, and one past the signed file offsets.
        vec![range(OFFSET, 0), range(OFFSET, length)],
        vec![range(i64::MAX as u64, length)],
    ];
    for table in tables {
        connected(0.001, |lane, rig| {
            let f = Fixture::new();
            let (result, writer) = f.write(lane, 7, &table, length, |_| {});
            assert_eq!(
                result,
                WriteResult {
                    status: libc::EPROTO,
                    ..WriteResult::default()
                }
            );
            assert!(writer.acks.is_empty() && f.calls().is_empty());
            f.verify(&table, 0);
            // The FINAL ends the write before its last cell: the lane
            // drops the data that still arrives.
            let record = response(7, result.status, 0);
            assert_eq!(finish(lane, 7, false, &record), Ok(()));
            finals(&drained(lane), 7, false, &record);
            idle(lane, rig);
        });
    }
}

/// A cell whose payload failed its check is not committed, nor is any cell
/// after it in its window: the window is received whole, then the ACK asks
/// for the cells from the bad one on, and the client sends them again.
#[test]
fn a_bad_payload_is_sent_again_from_its_cell() {
    // 225 data cells: the first window is the table and 192 of them, and
    // the last cell is short.
    let length = 14 * MIB + 17;
    let cells = 226;
    let all = |from: u64, to: u64| from..to;
    // The table.
    connected(0.001, |lane, rig| {
        let f = Fixture::new();
        damages(rig, &[(0, 1)]);
        let (result, writer) = f.simple(lane, 7, length, |_| {});
        assert_eq!(
            result,
            WriteResult {
                written: length,
                retries: 1,
                ..WriteResult::default()
            }
        );
        assert_eq!(writer.acks, [(0, BAD), (193, 0)]);
        let sent: Vec<_> = all(0, 193).chain(all(0, cells)).collect();
        assert_eq!(writer.sent, sent);
        // Nothing of the first pass was committed.
        assert_eq!(f.calls(), runs(length, &[(1, 225)]));
        f.verify(&[range(OFFSET, length)], length);
        idle(lane, rig);
    });
    // A data cell inside a run: the cells of the run before it are
    // committed, then the run goes on from it.
    connected(0.001, |lane, rig| {
        let f = Fixture::new();
        damages(rig, &[(37, 1)]);
        let (result, writer) = f.simple(lane, 7, length, |w| w.checked = vec![37]);
        assert_eq!(
            result,
            WriteResult {
                written: length,
                retries: 1,
                ..WriteResult::default()
            }
        );
        assert_eq!(writer.acks, [(37, BAD), (193, 0)]);
        let sent: Vec<_> = all(0, 193).chain(all(37, cells)).collect();
        assert_eq!(writer.sent, sent);
        assert_eq!(f.calls(), runs(length, &[(1, 36), (37, 225)]));
        f.verify(&[range(OFFSET, length)], length);
        idle(lane, rig);
    });
    // A window may be asked for again three times in a row, and the count
    // starts anew once a window ends clean. The last window's retries end,
    // as it does, without an ACK.
    connected(0.001, |lane, rig| {
        let f = Fixture::new();
        damages(rig, &[(37, 3), (225, 3)]);
        let (result, writer) = f.simple(lane, 7, length, |w| w.checked = vec![37]);
        assert_eq!(
            result,
            WriteResult {
                written: length,
                retries: 6,
                ..WriteResult::default()
            }
        );
        let acks = [
            (37, BAD),
            (37, BAD),
            (37, BAD),
            (193, 0),
            (225, BAD),
            (225, BAD),
            (225, BAD),
        ];
        assert_eq!(writer.acks, acks);
        assert_eq!(f.calls(), runs(length, &[(1, 36), (37, 225)]));
        f.verify(&[range(OFFSET, length)], length);
        idle(lane, rig);
    });
}

/// A fourth bad pass of one window ends the write with EBADMSG and no ACK:
/// the FINAL carries it, with the bytes committed before the bad cell.
#[test]
fn a_spent_retry_budget_ends_the_write() {
    let length = 14 * MIB + 17;
    for (bad, written) in [(0, 0), (37, 36 * FULL)] {
        connected(0.001, |lane, rig| {
            let f = Fixture::new();
            damages(rig, &[(bad, 100)]);
            let (result, writer) = f.simple(lane, 7, length, |w| w.checked = vec![37]);
            assert_eq!(
                result,
                WriteResult {
                    written,
                    retries: TLShareMaximumRetries as u64,
                    status: libc::EBADMSG,
                    ..WriteResult::default()
                }
            );
            assert_eq!(writer.acks, [(bad, BAD); TLShareMaximumRetries as usize]);
            // Four passes of the window from the bad cell on.
            assert_eq!(writer.sent.len() as u64, 193 + 3 * (193 - bad));
            f.verify(&[range(OFFSET, length)], written);
            let record = response(7, result.status, result.written);
            assert_eq!(finish(lane, 7, false, &record), Ok(()));
            finals(&drained(lane), 7, false, &record);
            idle(lane, rig);
        });
    }
}

/// A file error ends the write at once, with the bytes written before it:
/// no ACK is sent, the FINAL carries the error, and the lane drops the
/// write's data that still arrives and goes on to the next request.
#[test]
fn a_file_error_ends_the_write_and_the_lane_goes_on() {
    for code in [libc::ENOSPC, libc::EBADMSG] {
        connected(0.001, |lane, rig| {
            let f = Fixture::new();
            f.writes(|w| {
                w.short = 13;
                w.fail = 2;
                w.error = code;
            });
            let length = 13 * MIB;
            let (result, writer) = f.simple(lane, 7, length, |_| {});
            assert_eq!(
                result,
                WriteResult {
                    written: 13,
                    status: code,
                    ..WriteResult::default()
                }
            );
            assert!(writer.acks.is_empty());
            // The second pwritev went on from the short one.
            let calls = f.calls();
            assert_eq!(calls.len(), 2);
            assert_eq!((calls[1].0, calls[1].1[0]), (OFFSET + 13, PAYLOAD - 13));
            f.verify(&[range(OFFSET, length)], 13);
            let record = response(7, code, 13);
            assert_eq!(finish(lane, 7, false, &record), Ok(()));
            // The client had the whole window queued.
            assert_eq!(writer.sent.len(), 193);
            finals(&drained(lane), 7, false, &record);
            idle(lane, rig);
            // The next write on the lane.
            f.writes(|w| *w = Writes::default());
            let table = [range(20 * MIB, 3 * FULL)];
            let (result, _) = f.write(lane, 8, &table, 3 * FULL, |_| {});
            assert_eq!(
                result,
                WriteResult {
                    written: 3 * FULL,
                    ..WriteResult::default()
                }
            );
            f.verify(&table, 3 * FULL);
            let record = response(8, 0, 3 * FULL);
            assert_eq!(finish(lane, 8, false, &record), Ok(()));
            finals(&received(), 8, false, &record);
            idle(lane, rig);
        });
    }
    // A pwritev that writes nothing, or more than it was given, is EIO.
    for answer in [0, MIB as isize + 1] {
        connected(0.001, |lane, _| {
            let f = Fixture::new();
            f.writes(|w| w.answer = Some(answer));
            let (result, _) = f.simple(lane, 7, 2 * MIB, |_| {});
            assert_eq!(
                result,
                WriteResult {
                    status: libc::EIO,
                    ..WriteResult::default()
                }
            );
            assert_eq!(f.calls().len(), 1);
        });
    }
}

/// A write its client gives up in the middle of a window ends as
/// cancelled, with no error of the lane's: the run that was committed
/// stays in the file, the cells staged behind it are discarded, the lane
/// sent one FINAL with ECANCELED and no response, and it holds nothing of
/// the write. The next write on the lane is received in whole.
#[test]
fn a_cancelled_write_keeps_what_it_committed_and_discards_the_rest() {
    connected(0.001, |lane, rig| {
        let f = Fixture::new();
        let length = 40 * FULL;
        // The table, a run of 16 cells, and three cells of the next run.
        let (result, writer) = f.simple(lane, 7, length, |w| {
            w.until = 20;
            w.cancel = true;
        });
        assert_eq!(
            result,
            WriteResult {
                written: 16 * FULL,
                cancelled: true,
                ..WriteResult::default()
            }
        );
        assert_eq!(writer.sent, (0..20).collect::<Vec<_>>());
        assert!(writer.acks.is_empty() && writer.cancelled);
        assert!(!lane.open(7));
        assert_eq!(f.calls(), runs(length, &[(1, 16)]));
        f.verify(&[range(OFFSET, length)], 16 * FULL);
        // The lane's FINAL, and none of the session's.
        let record = response(7, 0, 16 * FULL);
        assert_eq!(finish(lane, 7, false, &record), Err(libc::EINVAL));
        let cells = drained(lane);
        assert_eq!(cells.len(), 1);
        let (header, payload) = &cells[0];
        assert_eq!(
            (header.kind, header.request, header.status, header.flags),
            (FINAL, 7, CANCELLED, 0)
        );
        assert!(payload.is_empty());
        idle(lane, rig);

        f.writes(|w| *w = Writes::default());
        let table = [range(20 * MIB, 3 * FULL)];
        let (result, _) = f.write(lane, 8, &table, 3 * FULL, |_| {});
        assert_eq!(
            result,
            WriteResult {
                written: 3 * FULL,
                ..WriteResult::default()
            }
        );
        let record = response(8, 0, 3 * FULL);
        assert_eq!(finish(lane, 8, false, &record), Ok(()));
        finals(&received(), 8, false, &record);
        idle(lane, rig);
    });
}

/// A write its client gave up before the lane's operation took it is not
/// received, and one given up between its last cell and the session's
/// FINAL has the lane's FINAL alone: both calls return without an error of
/// the lane's. A CANCEL that crosses the session's FINAL changes nothing.
#[test]
fn a_write_cancelled_around_its_operation_has_one_final() {
    let request = |length| cell::Request {
        operation: protocol::TLShareCellOperationWrite,
        count: 1,
        handle: 1,
        length,
        ..cell::Request::default()
    };
    let cancelled = |cells: &[(cell::Header, Vec<u8>)], id: u64| {
        let found: Vec<_> = cells
            .iter()
            .map(|(h, payload)| (h.kind, h.request, h.status, h.flags, payload.len()))
            .collect();
        assert_eq!(found, [(FINAL, id, CANCELLED, 0, 0)]);
    };
    connected(0.001, |lane, rig| {
        let f = Fixture::new();
        // Before the operation: the REQUEST's event is taken, and the
        // CANCEL's waits behind it.
        sends(|c| {
            c.request(7, &request(FULL));
            c.cancel(7);
        });
        let event = Event::Request {
            id: 7,
            request: request(FULL),
        };
        assert_eq!(lane.poll(), Ok(Some(event)));
        let result = receive(lane, f.file.as_raw_fd(), 7, 1, FULL);
        assert_eq!(
            result,
            WriteResult {
                cancelled: true,
                ..WriteResult::default()
            }
        );
        assert!(f.calls().is_empty());
        cancelled(&drained(lane), 7);
        // A write the server's checks refuse, given up the same way: the
        // refusal is not sent.
        sends(|c| {
            c.request(8, &request(FULL));
            c.cancel(8);
        });
        assert!(matches!(
            lane.poll(),
            Ok(Some(Event::Request { id: 8, .. }))
        ));
        let refusal = response(8, libc::EROFS, 0);
        assert_eq!(finish(lane, 8, true, &refusal), Ok(()));
        cancelled(&drained(lane), 8);
        idle(lane, rig);

        // Between the write's last cell and the session's FINAL. The
        // CANCEL lands in the turn that would post an ACK.
        let (result, _) = f.simple(lane, 9, 2 * FULL, |_| {});
        assert_eq!(result.written, 2 * FULL);
        sends(|c| c.cancel(9));
        assert_eq!(lane.ack(9, 3, 0), Ok(()));
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        assert!(!lane.open(9));
        let record = response(9, 0, 2 * FULL);
        assert_eq!(finish(lane, 9, false, &record), Ok(()));
        cancelled(&drained(lane), 9);
        f.verify(&[range(OFFSET, 2 * FULL)], 2 * FULL);
        idle(lane, rig);

        // A CANCEL that crosses the session's FINAL is ignored.
        let (result, _) = f.simple(lane, 10, 2 * FULL, |_| {});
        assert_eq!(result.written, 2 * FULL);
        sends(|c| c.cancel(10));
        let record = response(10, 0, 2 * FULL);
        assert_eq!(finish(lane, 10, false, &record), Ok(()));
        finals(&drained(lane), 10, false, &record);
        idle(lane, rig);
    });
}

/// A write that stops arriving ends with its session: at a stop, with the
/// session's TLS channel, and at the cell's deadline. The cells of a run
/// that never completed are not committed, and their staging slots are
/// free. The link, which may carry other channels, is not fenced.
#[test]
fn a_write_ends_with_the_lane_and_at_its_deadline() {
    for (fault, expected) in [
        ("stop", libc::EINTR),
        ("eof", libc::ECONNRESET),
        ("deadline", libc::ETIMEDOUT),
    ] {
        let tick = if fault == "deadline" { 1.0 } else { 0.001 };
        connected(tick, |lane, rig| {
            let f = Fixture::new();
            let turns = world(|w| w.turns);
            script(When::Turn(turns + 40), move || {
                world(|w| match fault {
                    "stop" => w.stopped = true,
                    "eof" => w.closed_at = Some((w.now, libc::ECONNRESET)),
                    _ => {}
                })
            });
            // The table and four cells of the first run.
            let (result, writer) = f.simple(lane, 7, 3 * MIB, |w| w.until = 5);
            assert_eq!(
                result,
                WriteResult {
                    transport_error: expected,
                    ..WriteResult::default()
                },
                "{fault}"
            );
            assert_eq!(writer.sent, [0, 1, 2, 3, 4]);
            assert!(writer.acks.is_empty() && f.calls().is_empty());
            f.verify(&[range(OFFSET, 3 * MIB)], 0);
            assert!(!rig.fence().is_set(), "{fault}");
            idle(lane, rig);
        });
    }
}

/// An interrupted pwritev is made again only while the session lives: a
/// stop that interrupts one ends the write, and the session, with nothing
/// more written.
#[test]
fn a_stop_interrupting_a_pwritev_ends_the_commit() {
    for data in [1, 13 * RUN as u64] {
        connected(0.001, |lane, rig| {
            let f = Fixture::new();
            f.writes(|w| {
                w.interrupt = true;
                w.stops = true;
            });
            let (result, writer) = f.simple(lane, 7, data * FULL, |_| {});
            assert_eq!(
                result,
                WriteResult {
                    status: libc::EINTR,
                    transport_error: libc::EINTR,
                    ..WriteResult::default()
                },
                "{data} cells"
            );
            assert!(writer.acks.is_empty());
            assert_eq!(f.calls().len(), 1);
            f.verify(&[range(OFFSET, data * FULL)], 0);
            assert_eq!(lane.live(), Err(libc::EINTR));
            assert!(!rig.fence().is_set());
        });
    }
}

/// A cell the lane refuses ends the write as a transport error: here the
/// client leaves a cell out.
#[test]
fn a_cell_out_of_order_ends_the_lane() {
    connected(0.001, |lane, _| {
        let f = Fixture::new();
        let length = 4 * FULL;
        let request = cell::Request {
            operation: protocol::TLShareCellOperationWrite,
            count: 1,
            handle: 1,
            length,
            ..cell::Request::default()
        };
        opens(lane, 7, &request);
        let mut table = [0; 16];
        protocol::encode_write_extents(&[range(OFFSET, length)], &mut table);
        sends(|c| {
            c.data(7, 0, 0, &table, true);
            c.data(7, 1, 0, patterned(0, PAYLOAD), false);
            c.data(7, 3, 2 * FULL, patterned(2 * FULL, PAYLOAD), false);
        });
        let result = receive(lane, f.file.as_raw_fd(), 7, 1, length);
        assert_eq!(
            result,
            WriteResult {
                transport_error: libc::EPROTO,
                ..WriteResult::default()
            }
        );
        assert!(f.calls().is_empty());
    });
}

/// Only an open write with a count and a length a WRITE request carries is
/// received: anything else is the caller's error, and takes no cell.
#[test]
fn a_write_that_is_not_open_or_not_a_write_is_not_received() {
    connected(0.001, |lane, rig| {
        let f = Fixture::new();
        let fd = f.file.as_raw_fd();
        let invalid = WriteResult {
            transport_error: libc::EINVAL,
            ..WriteResult::default()
        };
        assert_eq!(receive(lane, fd, 7, 1, 9), invalid);
        let request = cell::Request {
            operation: protocol::TLShareCellOperationWrite,
            count: 1,
            handle: 1,
            length: 9,
            ..cell::Request::default()
        };
        opens(lane, 7, &request);
        let extents = TLShareMaximumWriteExtents as usize;
        let bytes = TLShareMaximumWriteBytes as u64;
        let turns = world(|w| w.turns);
        for (id, count, length) in [
            (8, 1, 9),
            (7, 0, 9),
            (7, extents + 1, 9),
            (7, 1, 0),
            (7, 1, bytes + 1),
        ] {
            assert_eq!(receive(lane, fd, id, count, length), invalid);
        }
        assert!(lane.open(7) && f.calls().is_empty());
        // No call above made a turn.
        assert_eq!(world(|w| w.turns), turns);
        idle(lane, rig);
    });
}

/// A write the server's checks refuse is answered with a FINAL that says
/// Refused, before any of its data is taken: the lane drops the cells the
/// client sent before it saw the refusal.
#[test]
fn a_refused_write_is_one_final_and_its_data_is_dropped() {
    connected(0.001, |lane, rig| {
        let length = 3 * FULL;
        let request = cell::Request {
            operation: protocol::TLShareCellOperationWrite,
            count: 1,
            handle: 1,
            length,
            ..cell::Request::default()
        };
        opens(lane, 7, &request);
        let mut table = [0; 16];
        protocol::encode_write_extents(&[range(OFFSET, length)], &mut table);
        sends(|c| {
            c.data(7, 0, 0, &table, true);
            for sequence in 1..4 {
                let offset = (sequence - 1) * FULL;
                c.data(7, sequence, offset, patterned(offset, PAYLOAD), false);
            }
        });
        // A refusal has an errno, and a status is one.
        assert_eq!(finish(lane, 7, true, &response(7, 0, 0)), Err(libc::EINVAL));
        assert_eq!(
            finish(lane, 7, false, &response(7, -1, 0)),
            Err(libc::EINVAL)
        );
        assert!(lane.open(7));
        let record = response(7, libc::EROFS, 0);
        assert_eq!(finish(lane, 7, true, &record), Ok(()));
        assert!(!lane.open(7));
        finals(&drained(lane), 7, true, &record);
        idle(lane, rig);
    });
}
