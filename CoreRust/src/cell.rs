//! The fixed-length cell's codec: the header of every cell, a REQUEST's
//! record, and which DATA cell a request expects at each sequence. No packed
//! foreign references or I/O; the caller passes the checksum, as
//! protocol.rs's codecs take it.
//!
//! A header has two checksums. Its own covers its first 60 bytes, so a
//! receiver judges a header before it touches the payload. The payload's is
//! separate and follows the data header's rule (frame.rs): a sender checks
//! every payload under a full cell and about one in TLShareDataCheckEvery of
//! the full ones, drawn from the request and the sequence, and a header that
//! leaves out a check the rule draws does not decode, so a sender that stops
//! flagging fails rather than going unchecked. A cell with no payload has no
//! check and flags none.
//!
//! `Header::decode` takes a header exactly when its magic, version, checksum,
//! channel and flags hold and its kind's rules do, where every field a kind
//! does not use is zero. A REQUEST carries one request record, with no
//! sequence, offset or status. A DATA cell carries its index in sequence, its
//! first byte's offset and 1 byte to a full cell, with no status. An ACK
//! carries the next index it wants in sequence and status 0 or EBADMSG, with
//! no offset and no payload. A FINAL carries status 0 or an errno and either
//! no payload or one response record, with no sequence or offset, and only a
//! FINAL can say Refused, with an errno. A CANCEL names the request its
//! client gives up and nothing more: no sequence, offset, status, flag or
//! payload. What a header alone cannot say is its receiver's to check: that
//! linkSequence follows the last cell's, that the channel is one the queue
//! pair carries, and that the request is open and expects this cell.
#![forbid(unsafe_code)]
use crate::big_endian::{put_u32, put_u64, u32_at, u64_at};
use crate::frame::required;
use crate::protocol::{
    self, ReadBatchEntry, TLShareCellKindAck, TLShareCellKindCancel, TLShareCellKindData,
    TLShareCellKindFinal, TLShareCellKindRequest, TLShareCellMagic, TLShareCellOperationBatch,
    TLShareCellOperationRead, TLShareCellOperationWrite, TLShareCellPayloadBytes,
    TLShareCellPayloadChecked, TLShareCellRefused, TLShareMaximumReadBytes,
    TLShareMaximumWriteBytes, TLShareMaximumWriteExtents, TLShareProtocolVersion,
    TLShareReadBatchMaximum,
};

const HEADER: usize = size_of::<protocol::TLShareCellHeader>();
const REQUEST: usize = size_of::<protocol::TLShareCellRequest>();
const RESPONSE: usize = size_of::<protocol::TLShareResponseWire>();
const ENTRY: usize = size_of::<protocol::TLShareReadBatchEntryWire>();
const EXTENT: usize = size_of::<protocol::TLShareWriteExtentWire>();
const BATCH: usize = TLShareReadBatchMaximum as usize;
/// Where a request record's entries start.
const ENTRIES: usize = 32;
/// Where a header's checksum is, and the bytes it covers.
const CHECKSUM: usize = HEADER - 4;
/// A full cell's payload.
const PAYLOAD: u64 = TLShareCellPayloadBytes as u64;
const CHECKED: u32 = TLShareCellPayloadChecked as u32;
const REFUSED: u32 = TLShareCellRefused as u32;

/// One cell's header, host order. Fields a kind does not use are zero.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Header {
    pub kind: u32,
    /// The lane's channel number, never 0 in a cell.
    pub channel: u32,
    pub request: u64,
    /// A DATA cell's index in its request's data; the next index an ACK
    /// wants.
    pub sequence: u64,
    /// The offset of a DATA cell's first payload byte.
    pub offset: u64,
    /// The payload's bytes.
    pub payload: u32,
    pub flags: u32,
    /// An ACK's or a FINAL's: 0 or an errno.
    pub status: u32,
    /// The sender's count of the cells it sent on the queue pair, as decoded;
    /// `seal` writes the one it is given.
    pub link_sequence: u32,
    /// The CRC-32 of the payload when the flags say it is checked, else 0.
    pub payload_sum: u32,
}
impl Header {
    /// The header of DATA cell `sequence` of `request`, whose `payload`, at
    /// most a full cell, starts at `offset`: checked where the rule draws
    /// it, and whatever the rule draws when `always`, as a write's table is.
    /// An empty payload is never checked. With its kind replaced, at
    /// sequence and offset 0, it is the header of a REQUEST or of a FINAL
    /// and its response.
    pub fn data(
        channel: u32,
        request: u64,
        sequence: u64,
        offset: u64,
        payload: &[u8],
        always: bool,
        crc: impl Fn(&[u8]) -> u32,
    ) -> Self {
        let length = payload.len() as u32;
        let checked = length != 0 && (always || required(request, sequence, length));
        Self {
            kind: TLShareCellKindData,
            channel,
            request,
            sequence,
            offset,
            payload: length,
            flags: if checked { CHECKED } else { 0 },
            status: 0,
            link_sequence: 0,
            payload_sum: if checked { crc(payload) } else { 0 },
        }
    }
    /// Seals the header into `out` as the cell the sender counts
    /// `link_sequence`, in place of the header's own count.
    pub fn seal(&self, link_sequence: u32, out: &mut [u8; HEADER], crc: impl Fn(&[u8]) -> u32) {
        for (at, value) in [
            (0, TLShareCellMagic as u32),
            (4, TLShareProtocolVersion as u32),
            (8, self.kind),
            (12, self.channel),
            (40, self.payload),
            (44, self.flags),
            (48, self.status),
            (52, link_sequence),
            (56, self.payload_sum),
        ] {
            put_u32(out, at, value);
        }
        for (at, value) in [(16, self.request), (24, self.sequence), (32, self.offset)] {
            put_u64(out, at, value);
        }
        let checksum = crc(&out[..CHECKSUM]);
        put_u32(out, CHECKSUM, checksum);
    }
    /// The header in the first 64 of `bytes`, a cell or its start: magic,
    /// version, a CRC-32 over the bytes before the checksum, a nonzero
    /// channel, known flags, and its kind's rules, the payload check where
    /// the rule draws it among them. The link checks that the link sequence
    /// follows the last cell's.
    pub fn decode(bytes: &[u8], crc: impl Fn(&[u8]) -> u32) -> Option<Self> {
        let bytes = bytes.get(..HEADER)?;
        if u32_at(bytes, 0) as u64 != TLShareCellMagic as u64
            || u32_at(bytes, 4) as u64 != TLShareProtocolVersion as u64
            || crc(&bytes[..CHECKSUM]) != u32_at(bytes, CHECKSUM)
        {
            return None;
        }
        let header = Self {
            kind: u32_at(bytes, 8),
            channel: u32_at(bytes, 12),
            request: u64_at(bytes, 16),
            sequence: u64_at(bytes, 24),
            offset: u64_at(bytes, 32),
            payload: u32_at(bytes, 40),
            flags: u32_at(bytes, 44),
            status: u32_at(bytes, 48),
            link_sequence: u32_at(bytes, 52),
            payload_sum: u32_at(bytes, 56),
        };
        header.valid().then_some(header)
    }
    /// Whether the checksum covers the payload.
    fn checked(&self) -> bool {
        self.flags & CHECKED != 0
    }
    /// The rules `decode` holds a header's fields to.
    fn valid(&self) -> bool {
        const REQUEST_KIND: u64 = TLShareCellKindRequest as u64;
        const DATA: u64 = TLShareCellKindData as u64;
        const ACK: u64 = TLShareCellKindAck as u64;
        const FINAL: u64 = TLShareCellKindFinal as u64;
        const CANCEL: u64 = TLShareCellKindCancel as u64;
        let refused = self.flags & REFUSED != 0;
        let checked = self.checked();
        let payload = self.payload as usize;
        // An empty payload has no check, any other has the one the rule
        // draws, and an unchecked one carries no sum.
        let drawn = payload != 0 && required(self.request, self.sequence, self.payload);
        if self.channel == 0
            || self.flags & !(CHECKED | REFUSED) != 0
            || (payload == 0 && checked)
            || (drawn && !checked)
            || (!checked && self.payload_sum != 0)
        {
            return false;
        }
        let placed = self.sequence == 0 && self.offset == 0;
        match self.kind as u64 {
            REQUEST_KIND => placed && self.status == 0 && !refused && payload == REQUEST,
            DATA => self.status == 0 && !refused && (1..=PAYLOAD).contains(&(payload as u64)),
            ACK => {
                self.offset == 0
                    && payload == 0
                    && !refused
                    && (self.status == 0 || self.status as u64 == libc::EBADMSG as u64)
            }
            FINAL => {
                placed
                    && (payload == 0 || payload == RESPONSE)
                    && self.status <= i32::MAX as u32
                    && (!refused || self.status != 0)
            }
            // A header alone: with no payload it carries no check either.
            CANCEL => placed && self.status == 0 && !refused && payload == 0,
            _ => false,
        }
    }
    /// Whether `payload` is the one this header names: its length, and its
    /// checksum where the header flags it.
    pub fn intact(&self, payload: &[u8], crc: impl Fn(&[u8]) -> u32) -> bool {
        payload.len() == self.payload as usize
            && (!self.checked() || crc(payload) == self.payload_sum)
    }
}

/// One request record, host order: a REQUEST cell's payload. Fields an
/// operation does not use are zero.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Request {
    pub operation: u32,
    /// A BATCH's entries; the ranges of a WRITE's table.
    pub count: u32,
    pub handle: u64,
    pub offset: u64,
    /// The bytes a READ reads; a WRITE's data bytes.
    pub length: u64,
    pub entries: [ReadBatchEntry; BATCH],
}
impl Request {
    /// A BATCH's entries; none for every other operation.
    pub fn entries(&self) -> &[ReadBatchEntry] {
        if self.operation as u64 == TLShareCellOperationBatch as u64 {
            &self.entries[..(self.count as usize).min(BATCH)]
        } else {
            &[]
        }
    }
}

/// Seals `r` into one complete request record.
pub fn encode_request(r: &Request, out: &mut [u8; REQUEST]) {
    out.fill(0);
    put_u32(out, 0, r.operation);
    put_u32(out, 4, r.count);
    put_u64(out, 8, r.handle);
    put_u64(out, 16, r.offset);
    put_u64(out, 24, r.length);
    for (index, entry) in r.entries().iter().enumerate() {
        let at = ENTRIES + index * ENTRY;
        put_u64(out, at, entry.handle);
        put_u64(out, at + 8, entry.offset);
        put_u32(out, at + 16, entry.length);
    }
}

/// A complete request record: exact length and its operation's rules. A
/// BATCH is 1 to TLShareReadBatchMaximum entries, each a nonzero handle and
/// 1 byte to a message's payload ending at a signed offset, with no handle
/// or range of its own; a READ is a nonzero handle's range of 1 byte to
/// TLShareMaximumReadBytes ending at a signed offset; a WRITE is a nonzero
/// handle, a table of 1 to TLShareMaximumWriteExtents ranges and 1 byte to
/// TLShareMaximumWriteBytes of data, with no offset. Every entry a record
/// does not use is zero. The server checks the handle, the range and the
/// request's order itself.
pub fn request(bytes: &[u8]) -> Option<Request> {
    const BATCH_OPERATION: u64 = TLShareCellOperationBatch as u64;
    const READ: u64 = TLShareCellOperationRead as u64;
    const WRITE: u64 = TLShareCellOperationWrite as u64;
    if bytes.len() != REQUEST {
        return None;
    }
    let mut r = Request {
        operation: u32_at(bytes, 0),
        count: u32_at(bytes, 4),
        handle: u64_at(bytes, 8),
        offset: u64_at(bytes, 16),
        length: u64_at(bytes, 24),
        entries: [ReadBatchEntry::default(); BATCH],
    };
    let operation = r.operation as u64;
    let count = r.count as usize;
    let entries = match operation {
        BATCH_OPERATION if (1..=BATCH).contains(&count) => count,
        BATCH_OPERATION => return None,
        _ => 0,
    };
    if bytes[ENTRIES + entries * ENTRY..].iter().any(|&b| b != 0) {
        return None;
    }
    for (index, entry) in r.entries[..entries].iter_mut().enumerate() {
        let at = ENTRIES + index * ENTRY;
        *entry = protocol::batch_entry(&bytes[at..at + ENTRY])?;
    }
    let valid = match operation {
        BATCH_OPERATION => r.handle == 0 && r.offset == 0 && r.length == 0,
        READ => {
            count == 0
                && r.handle != 0
                && (1..=TLShareMaximumReadBytes as u64).contains(&r.length)
                && r.offset <= i64::MAX as u64 - r.length
        }
        WRITE => {
            (1..=TLShareMaximumWriteExtents as usize).contains(&count)
                && r.handle != 0
                && r.offset == 0
                && (1..=TLShareMaximumWriteBytes as u64).contains(&r.length)
        }
        _ => false,
    };
    valid.then_some(r)
}

/// The cells `length` bytes of one range take: a full payload each, and the
/// last one the rest.
pub fn cells(length: u64) -> u64 {
    length.div_ceil(PAYLOAD)
}

/// Cell `index` of a range of `length` bytes: where its payload starts in
/// the range, and its bytes. None past the range's last cell.
fn part(length: u64, index: u64) -> Option<(u64, u32)> {
    let start = index.checked_mul(PAYLOAD)?;
    (start < length).then(|| (start, (length - start).min(PAYLOAD) as u32))
}

/// What DATA cell `sequence` of a batch of `entries` carries: its entry's
/// index, the file offset of its first byte and its payload's bytes. The
/// entries travel in order, each starts a new cell, and the sequence counts
/// across the whole batch. None past the batch's last cell.
pub fn batch_cell(entries: &[ReadBatchEntry], sequence: u64) -> Option<(usize, u64, u32)> {
    // The cells from this entry's first to the one wanted.
    let mut ahead = sequence;
    for (index, entry) in entries.iter().enumerate() {
        let length = u64::from(entry.length);
        if let Some((start, bytes)) = part(length, ahead) {
            return Some((index, entry.offset.checked_add(start)?, bytes));
        }
        ahead -= cells(length);
    }
    None
}

/// What DATA cell `sequence` of a read of `length` bytes at `offset`
/// carries: the file offset of its first byte and its payload's bytes. None
/// past the read's last cell.
pub fn read_cell(offset: u64, length: u64, sequence: u64) -> Option<(u64, u32)> {
    let (start, bytes) = part(length, sequence)?;
    Some((offset.checked_add(start)?, bytes))
}

/// What DATA cell `sequence` of a write carries, whose table names `count`
/// ranges and whose data is `length` bytes: the offset its header carries
/// and its payload's bytes. Cell 0 is the table, at offset 0, and the data
/// follows from cell 1 at its offset in the write's data. None past the
/// write's last cell, and for a table that is empty or more than one cell.
pub fn write_cell(count: usize, length: u64, sequence: u64) -> Option<(u64, u32)> {
    match sequence.checked_sub(1) {
        Some(index) => part(length, index),
        None => {
            let table = count.checked_mul(EXTENT)? as u64;
            (1..=PAYLOAD).contains(&table).then_some((0, table as u32))
        }
    }
}

#[cfg(test)]
#[path = "cell_tests.rs"]
mod tests;
