//! Properties of the share protocol's records and frames. Each decoder takes
//! exactly what the protocol's rules, written out here field by field,
//! allow; a sealed frame opens to what was sealed; and no other length, no
//! flipped bit and no byte change the rules forbid gets a sealed frame past
//! its decoder. A frame under a CRC-32 is built from a valid value, changed,
//! and sealed again, since random bytes never pass the checksum.
use crate::{
    big_endian::{put_u32, put_u64, u32_at, u64_at},
    cell::{self, Header as CellHeader, Request as CellRequest},
    crc::checksum as crc,
    frame::{DataHeader, required},
    protocol::{self, ReadBatchEntry, Request},
};
use proptest::{prelude::*, sample::Index};

const RESPONSE: usize = size_of::<protocol::TLShareResponseWire>();
const HEADER: usize = size_of::<protocol::TLShareDataHeader>();
const BATCH: usize = protocol::TLShareReadBatchMaximum as usize;
/// A batch entry's size.
const ENTRY: usize = 24;
const VERSION: u32 = protocol::TLShareProtocolVersion as u32;
const PAYLOAD: u64 = protocol::TLSharePayloadBytes as u64;
const SIGNED: u64 = i64::MAX as u64;
const EBADMSG: u32 = libc::EBADMSG as u32;
const CELL_HEADER: usize = size_of::<protocol::TLShareCellHeader>();
const CELL_REQUEST: usize = size_of::<protocol::TLShareCellRequest>();
/// A full cell's payload.
const CELL: u64 = protocol::TLShareCellPayloadBytes as u64;
/// Where a request record's entries start.
const CELL_ENTRIES: usize = 32;
const CHECKED: u32 = protocol::TLShareCellPayloadChecked as u32;
const REFUSED: u32 = protocol::TLShareCellRefused as u32;

/// Seals the record of `bytes` that ends at `end` again: the CRC-32 of the
/// bytes before its last four, in them.
fn reseal(bytes: &mut [u8], end: usize) {
    let checksum = crc(&bytes[..end - 4]);
    put_u32(bytes, end - 4, checksum);
}

/// Zero half the time, any value otherwise.
fn zero_or_any() -> impl Strategy<Value = u64> {
    prop_oneof![Just(0), any::<u64>()]
}
/// A count of bytes up to `maximum`: its edges, values within, and any.
fn length(maximum: u64) -> impl Strategy<Value = u64> {
    prop_oneof![
        1 => Just(0),
        1 => Just(1),
        2 => Just(maximum),
        2 => Just(maximum + 1),
        2 => 1..=maximum,
        1 => any::<u64>(),
    ]
}
/// An offset for a range of `length` bytes: around the last one a signed
/// 64-bit end allows, or any.
fn offset(length: u64) -> impl Strategy<Value = u64> {
    let last = SIGNED.wrapping_sub(length);
    prop_oneof![
        Just(0),
        Just(last),
        Just(last.wrapping_add(1)),
        Just(last.wrapping_sub(1)),
        any::<u64>(),
    ]
}
/// A range of up to `maximum` bytes, valid or not.
fn range(maximum: u64) -> impl Strategy<Value = (u64, u64)> {
    length(maximum).prop_flat_map(|length| (offset(length), Just(length)))
}

/// A request's wire fields, in their own order.
#[derive(Clone, Copy, Debug)]
struct RequestFields {
    magic: u32,
    version: u32,
    operation: u32,
    flags: u32,
    request_id: u64,
    handle: u64,
    generation: u64,
    offset: u64,
    length: u64,
    mode: u32,
    path_length: u32,
    second_path_length: u32,
    reserved: u32,
}
impl RequestFields {
    fn wire(&self) -> [u8; 72] {
        let mut bytes = [0; 72];
        for (at, value) in [
            (0, self.magic),
            (4, self.version),
            (8, self.operation),
            (12, self.flags),
            (56, self.mode),
            (60, self.path_length),
            (64, self.second_path_length),
            (68, self.reserved),
        ] {
            put_u32(&mut bytes, at, value);
        }
        for (at, value) in [
            (16, self.request_id),
            (24, self.handle),
            (32, self.generation),
            (40, self.offset),
            (48, self.length),
        ] {
            put_u64(&mut bytes, at, value);
        }
        bytes
    }
    /// The request the share takes these fields for on a primary lane, or
    /// on an auxiliary lane, which carries nothing but doorbells: a nonzero
    /// request ID, an operation from Stat to Doorbell but ReadBatch, which
    /// travels only on the RDMA queue pair, paths of at most
    /// TLShareMaximumPathBytes, and for a doorbell every other field zero.
    fn taken(&self, auxiliary: bool) -> Option<Request> {
        let doorbell = self.operation == protocol::TLShareOperationDoorbell;
        let bare = self.flags == 0
            && self.handle == 0
            && self.generation == 0
            && self.offset == 0
            && self.length == 0
            && self.mode == 0
            && self.path_length == 0
            && self.second_path_length == 0
            && self.reserved == 0;
        let most = protocol::TLShareMaximumPathBytes as u32;
        (self.magic == protocol::TLShareRequestMagic as u32
            && self.version == VERSION
            && self.request_id != 0
            && (protocol::TLShareOperationStat..=protocol::TLShareOperationDoorbell)
                .contains(&self.operation)
            && self.operation != protocol::TLShareOperationReadBatch
            && self.path_length <= most
            && self.second_path_length <= most
            && (doorbell || !auxiliary)
            && (bare || !doorbell))
            .then_some(Request {
                request_id: self.request_id,
                handle: self.handle,
                generation: self.generation,
                offset: self.offset,
                length: self.length,
                operation: self.operation,
                flags: self.flags,
                mode: self.mode,
                path_length: self.path_length,
                second_path_length: self.second_path_length,
            })
    }
}
fn request_fields() -> impl Strategy<Value = RequestFields> {
    let small = || prop_oneof![3 => Just(0_u32), 1 => any::<u32>()];
    let path = || {
        prop_oneof![
            Just(0),
            Just(4096_u32),
            Just(4097),
            0..=4096_u32,
            any::<u32>()
        ]
    };
    (
        (
            prop_oneof![9 => Just(protocol::TLShareRequestMagic as u32), 1 => any::<u32>()],
            prop_oneof![9 => Just(VERSION), 1 => Just(VERSION - 1), 1 => Just(VERSION + 1)],
            prop_oneof![
                6 => 0..=21_u32,
                2 => Just(protocol::TLShareOperationDoorbell),
                1 => any::<u32>()
            ],
            small(),
            prop_oneof![1 => Just(0_u64), 6 => any::<u64>()],
        ),
        (
            prop_oneof![3 => Just(0_u64), 1 => any::<u64>()],
            prop_oneof![3 => Just(0_u64), 1 => any::<u64>()],
            prop_oneof![3 => Just(0_u64), 1 => any::<u64>()],
            prop_oneof![3 => Just(0_u64), 1 => any::<u64>()],
        ),
        (small(), path(), path(), small()),
        // A bare header: every field after the operation zero but its ID,
        // and maybe one of them, which is nonzero.
        prop_oneof![3 => Just(None), 2 => (0..10_usize).prop_map(Some)],
    )
        .prop_map(
            |(
                (magic, version, operation, flags, request_id),
                (handle, generation, offset, length),
                (mode, path_length, second_path_length, reserved),
                bare,
            )| {
                (
                    RequestFields {
                        magic,
                        version,
                        operation,
                        flags,
                        request_id,
                        handle,
                        generation,
                        offset,
                        length,
                        mode,
                        path_length,
                        second_path_length,
                        reserved,
                    },
                    bare,
                )
            },
        )
        .prop_map(|(fields, bare)| {
            let Some(kept) = bare else {
                return fields;
            };
            let mut bare = RequestFields {
                flags: 0,
                handle: 0,
                generation: 0,
                offset: 0,
                length: 0,
                mode: 0,
                path_length: 0,
                second_path_length: 0,
                reserved: 0,
                ..fields
            };
            match kept {
                0 => bare.flags = fields.flags | 1,
                1 => bare.handle = fields.handle | 1,
                2 => bare.generation = fields.generation | 1,
                3 => bare.offset = fields.offset | 1,
                4 => bare.length = fields.length | 1,
                5 => bare.mode = fields.mode | 1,
                6 => bare.path_length = fields.path_length | 1,
                7 => bare.second_path_length = fields.second_path_length | 1,
                8 => bare.reserved = fields.reserved | 1,
                _ => {}
            }
            bare
        })
}

fn valid_entry() -> impl Strategy<Value = ReadBatchEntry> {
    (
        any::<u64>().prop_map(|handle| handle.max(1)),
        prop_oneof![Just(1), Just(PAYLOAD), 1..=PAYLOAD],
    )
        .prop_flat_map(|(handle, length)| {
            (
                Just(handle),
                prop_oneof![Just(SIGNED - length), 0..=SIGNED - length],
                Just(length as u32),
            )
        })
        .prop_map(|(handle, offset, length)| ReadBatchEntry {
            handle,
            offset,
            length,
        })
}
/// Bytes that make names: letters, dots, both bytes of 'é', a byte that is
/// never UTF-8, and NUL.
fn name_byte() -> impl Strategy<Value = u8> {
    prop::sample::select(vec![b'a', b'.', 0xc3, 0xa9, 0xff, 0])
}
/// Path components: short ones of those bytes, some empty, and runs of a
/// letter on either side of NAME_MAX.
fn path_component() -> impl Strategy<Value = Vec<u8>> {
    prop_oneof![
        6 => prop::collection::vec(name_byte(), 0..4),
        1 => (253..=257_usize).prop_map(|length| vec![b'a'; length]),
    ]
}
/// A listing record of `name`, its length at nameLength, after `magic` and
/// `fill` attributes.
fn listing(name: &[u8], fill: u8, magic: u32) -> Vec<u8> {
    let mut record = vec![fill; 80];
    put_u32(&mut record, 0, magic);
    put_u32(&mut record, 12, name.len() as u32);
    record.extend_from_slice(name);
    record
}
/// Whether a listing names `name`: a nonempty UTF-8 name, neither "." nor
/// "..", with no NUL or '/'.
fn listed(name: &[u8]) -> bool {
    !name.is_empty()
        && name != b"."
        && name != b".."
        && !name.contains(&0)
        && !name.contains(&b'/')
        && std::str::from_utf8(name).is_ok()
}

/// A GID: mostly one gid_valid takes, and otherwise zero or starting with
/// 0xff.
fn gid() -> impl Strategy<Value = [u8; 16]> {
    prop_oneof![
        3 => any::<[u8; 16]>().prop_map(|mut gid| {
            gid[0] = gid[0].min(0xfe);
            gid[15] |= 1;
            gid
        }),
        1 => Just([0; 16]),
        1 => any::<[u8; 16]>().prop_map(|mut gid| {
            gid[0] = 0xff;
            gid
        }),
    ]
}
/// Whether a proof may carry `gid`: not all zero, and not starting with
/// 0xff.
fn gid_valid(gid: &[u8; 16]) -> bool {
    gid[0] != 0xff && gid.iter().any(|&b| b != 0)
}
fn proof_of(role: u32, nonce: &[u8; 32], client: &[u8; 16], server: &[u8; 16]) -> [u8; 80] {
    let mut proof = [0; 80];
    put_u32(&mut proof, 0, protocol::TLShareRDMAProofMagic as u32);
    put_u32(&mut proof, 4, protocol::TLShareRDMAProofVersion as u32);
    put_u32(&mut proof, 8, role);
    proof[16..48].copy_from_slice(nonce);
    proof[48..64].copy_from_slice(client);
    proof[64..80].copy_from_slice(server);
    proof
}

/// A valid cell header of each kind on any channel but 0, as a sender builds
/// it: the fields its kind does not use zero, and its payload checked where
/// the rule draws it or the sender chose to, never when it is empty.
fn valid_cell_header() -> impl Strategy<Value = CellHeader> {
    let request = Just(CellHeader {
        kind: protocol::TLShareCellKindRequest,
        payload: CELL_REQUEST as u32,
        ..CellHeader::default()
    });
    let data = (
        any::<u64>(),
        any::<u64>(),
        prop_oneof![Just(1), Just(CELL - 1), Just(CELL), 1..=CELL],
    )
        .prop_map(|(sequence, offset, payload)| CellHeader {
            kind: protocol::TLShareCellKindData,
            sequence,
            offset,
            payload: payload as u32,
            ..CellHeader::default()
        });
    let acknowledgement =
        (any::<u64>(), prop::sample::select(vec![0, EBADMSG])).prop_map(|(sequence, status)| {
            CellHeader {
                kind: protocol::TLShareCellKindAck,
                sequence,
                status,
                ..CellHeader::default()
            }
        });
    let errno = || prop_oneof![Just(1_u32), Just(i32::MAX as u32), 1..=i32::MAX as u32];
    let last = (
        prop::sample::select(vec![0, RESPONSE as u32]),
        prop_oneof![
            prop_oneof![Just(0), errno()].prop_map(|status| (0, status)),
            errno().prop_map(|status| (REFUSED, status)),
        ],
    )
        .prop_map(|(payload, (flags, status))| CellHeader {
            kind: protocol::TLShareCellKindFinal,
            payload,
            flags,
            status,
            ..CellHeader::default()
        });
    let cancel = Just(CellHeader {
        kind: protocol::TLShareCellKindCancel,
        ..CellHeader::default()
    });
    (
        prop_oneof![Just(1), Just(u32::MAX), 1..=u32::MAX],
        any::<u64>(),
        prop_oneof![1 => request, 2 => data, 1 => acknowledgement, 1 => last, 1 => cancel],
        any::<bool>(),
        any::<u32>(),
    )
        .prop_map(|(channel, request, h, always, sum)| {
            let checked = h.payload != 0 && (always || required(request, h.sequence, h.payload));
            CellHeader {
                channel,
                request,
                flags: h.flags | if checked { CHECKED } else { 0 },
                payload_sum: if checked { sum } else { 0 },
                ..h
            }
        })
}
/// One field of a cell header set to a value its rules care about.
#[derive(Clone, Copy, Debug)]
enum CellChange {
    Kind(u32),
    Channel(u32),
    Sequence(u64),
    Offset(u64),
    Payload(u32),
    Flags(u32),
    Status(u32),
    PayloadSum(u32),
}
fn cell_change() -> impl Strategy<Value = CellChange> {
    let full = CELL as u32;
    prop_oneof![
        prop_oneof![0..=6_u32, any::<u32>()].prop_map(CellChange::Kind),
        prop_oneof![Just(0), any::<u32>()].prop_map(CellChange::Channel),
        zero_or_any().prop_map(CellChange::Sequence),
        zero_or_any().prop_map(CellChange::Offset),
        prop_oneof![
            Just(0),
            Just(1),
            Just(RESPONSE as u32),
            Just(CELL_REQUEST as u32),
            Just(full),
            Just(full + 1),
            0..=full,
            any::<u32>(),
        ]
        .prop_map(CellChange::Payload),
        prop_oneof![0..=7_u32, any::<u32>()].prop_map(CellChange::Flags),
        prop_oneof![
            Just(0),
            Just(EBADMSG),
            Just(i32::MAX as u32),
            Just(1 << 31),
            any::<u32>(),
        ]
        .prop_map(CellChange::Status),
        prop_oneof![Just(0), any::<u32>()].prop_map(CellChange::PayloadSum),
    ]
}
impl CellChange {
    fn apply(self, h: &mut CellHeader) {
        match self {
            CellChange::Kind(kind) => h.kind = kind,
            CellChange::Channel(channel) => h.channel = channel,
            CellChange::Sequence(value) => h.sequence = value,
            CellChange::Offset(value) => h.offset = value,
            CellChange::Payload(value) => h.payload = value,
            CellChange::Flags(value) => h.flags = value,
            CellChange::Status(value) => h.status = value,
            CellChange::PayloadSum(value) => h.payload_sum = value,
        }
    }
}
/// Whether a receiver takes the header `h`, by its channel, which is not 0,
/// its flags, which are PayloadChecked, Refused or both, its payload check
/// and its kind's rules. An empty payload has no check and no sum; any
/// other is checked where the rule draws it, and carries no sum unchecked.
/// A REQUEST is one request record, with no sequence, offset or status; a
/// DATA cell 1 byte to a full payload, with no status; an ACK no payload
/// and no offset, with status 0 or EBADMSG; a FINAL no payload or one
/// response record, no sequence or offset and a status of at most
/// i32::MAX, which is not 0 when it says Refused, as only a FINAL can; a
/// CANCEL no payload, sequence, offset or status. The link sequence and the
/// channel's number are the link's to check.
fn cell_header_taken(h: &CellHeader) -> bool {
    let checked = h.flags & CHECKED != 0;
    let refused = h.flags & REFUSED != 0;
    let payload = u64::from(h.payload);
    let sum = match (payload, checked) {
        (0, _) => !checked && h.payload_sum == 0,
        (_, true) => true,
        (_, false) => h.payload_sum == 0 && !required(h.request, h.sequence, h.payload),
    };
    let placed = h.sequence == 0 && h.offset == 0;
    h.channel != 0
        && h.flags & !(CHECKED | REFUSED) == 0
        && sum
        && match h.kind {
            protocol::TLShareCellKindRequest => {
                placed && h.status == 0 && !refused && payload == CELL_REQUEST as u64
            }
            protocol::TLShareCellKindData => {
                h.status == 0 && !refused && (1..=CELL).contains(&payload)
            }
            protocol::TLShareCellKindAck => {
                h.offset == 0 && (h.status == 0 || h.status == EBADMSG) && !refused && payload == 0
            }
            protocol::TLShareCellKindFinal => {
                placed
                    && (payload == 0 || payload == RESPONSE as u64)
                    && h.status <= i32::MAX as u32
                    && (!refused || h.status != 0)
            }
            protocol::TLShareCellKindCancel => placed && h.status == 0 && !refused && payload == 0,
            _ => false,
        }
}
fn sealed_cell_header(h: &CellHeader, link_sequence: u32) -> [u8; CELL_HEADER] {
    let mut bytes = [0; CELL_HEADER];
    h.seal(link_sequence, &mut bytes, crc);
    bytes
}
/// What a receiver makes of a header whose checksum is right, read field by
/// field: its magic and version, and then its rules.
fn cell_header_read(bytes: &[u8; CELL_HEADER]) -> Option<CellHeader> {
    let h = CellHeader {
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
    (u32_at(bytes, 0) == protocol::TLShareCellMagic as u32
        && u32_at(bytes, 4) == VERSION
        && cell_header_taken(&h))
    .then_some(h)
}

/// A valid request record of each operation, as encode_request writes it
/// and request returns it: the fields its operation does not use zero, and
/// no entries past a BATCH's count.
fn valid_cell_request() -> impl Strategy<Value = CellRequest> {
    let nonzero = || any::<u64>().prop_map(|value| value.max(1));
    let batch = prop::collection::vec(valid_entry(), 1..=BATCH).prop_map(|list| {
        let mut entries = [ReadBatchEntry::default(); BATCH];
        entries[..list.len()].copy_from_slice(&list);
        CellRequest {
            operation: protocol::TLShareCellOperationBatch,
            count: list.len() as u32,
            entries,
            ..CellRequest::default()
        }
    });
    let most = protocol::TLShareMaximumReadBytes as u64;
    let read = (nonzero(), prop_oneof![Just(1), Just(most), 1..=most])
        .prop_flat_map(|(handle, length)| {
            (
                Just((handle, length)),
                prop_oneof![Just(SIGNED - length), 0..=SIGNED - length],
            )
        })
        .prop_map(|((handle, length), offset)| CellRequest {
            operation: protocol::TLShareCellOperationRead,
            handle,
            offset,
            length,
            ..CellRequest::default()
        });
    let most = protocol::TLShareMaximumWriteBytes as u64;
    let extents = protocol::TLShareMaximumWriteExtents as u32;
    let write = (
        nonzero(),
        prop_oneof![Just(1), Just(extents), 1..=extents],
        prop_oneof![Just(1), Just(most), 1..=most],
    )
        .prop_map(|(handle, count, length)| CellRequest {
            operation: protocol::TLShareCellOperationWrite,
            count,
            handle,
            length,
            ..CellRequest::default()
        });
    prop_oneof![batch, read, write]
}
/// One field of a request record set to a value its rules care about.
#[derive(Clone, Copy, Debug)]
enum CellRequestChange {
    Operation(u32),
    Count(u32),
    Handle(u64),
    Range(u64, u64),
    EntryHandle(Index, u64),
    EntryRange(Index, u64, u32),
}
fn cell_request_change() -> impl Strategy<Value = CellRequestChange> {
    let read = protocol::TLShareMaximumReadBytes as u64;
    let extents = protocol::TLShareMaximumWriteExtents as u32;
    prop_oneof![
        1 => prop_oneof![0..=4_u32, any::<u32>()].prop_map(CellRequestChange::Operation),
        1 => prop_oneof![0..=13_u32, Just(extents), Just(extents + 1), Just(u32::MAX)]
            .prop_map(CellRequestChange::Count),
        1 => zero_or_any().prop_map(CellRequestChange::Handle),
        3 => range(read).prop_map(|(offset, length)| CellRequestChange::Range(offset, length)),
        1 => (any::<Index>(), zero_or_any())
            .prop_map(|(at, handle)| CellRequestChange::EntryHandle(at, handle)),
        3 => (any::<Index>(), range(PAYLOAD)).prop_map(|(at, (offset, length))| {
            CellRequestChange::EntryRange(at, offset, length as u32)
        }),
    ]
}
impl CellRequestChange {
    fn apply(self, r: &mut CellRequest) {
        match self {
            CellRequestChange::Operation(operation) => r.operation = operation,
            CellRequestChange::Count(count) => r.count = count,
            CellRequestChange::Handle(value) => r.handle = value,
            CellRequestChange::Range(offset, length) => (r.offset, r.length) = (offset, length),
            CellRequestChange::EntryHandle(at, handle) => {
                r.entries[at.index(BATCH)].handle = handle
            }
            CellRequestChange::EntryRange(at, offset, length) => {
                let entry = &mut r.entries[at.index(BATCH)];
                (entry.offset, entry.length) = (offset, length);
            }
        }
    }
}
/// Whether the share takes the record `r`, by its operation's rules: a
/// BATCH of 1 to TLShareReadBatchMaximum entries, each a nonzero handle and
/// 1 byte to a payload whose end is a signed offset, with no handle or
/// range of its own; a READ of no entries, a nonzero handle's range of 1
/// byte to 1 GiB whose end is a signed offset; a WRITE of a table of 1 to
/// TLShareMaximumWriteExtents ranges, with a nonzero handle, no offset and
/// 1 byte to 1 GiB of data.
fn cell_request_taken(r: &CellRequest) -> bool {
    let entry = |e: &ReadBatchEntry| {
        e.handle != 0
            && (1..=PAYLOAD).contains(&u64::from(e.length))
            && e.offset <= SIGNED - u64::from(e.length)
    };
    let count = r.count as usize;
    match r.operation {
        protocol::TLShareCellOperationBatch => {
            (1..=BATCH).contains(&count)
                && r.entries[..count].iter().all(entry)
                && r.handle == 0
                && r.offset == 0
                && r.length == 0
        }
        protocol::TLShareCellOperationRead => {
            count == 0
                && r.handle != 0
                && (1..=protocol::TLShareMaximumReadBytes as u64).contains(&r.length)
                && r.offset <= SIGNED - r.length
        }
        protocol::TLShareCellOperationWrite => {
            (1..=protocol::TLShareMaximumWriteExtents as usize).contains(&count)
                && r.handle != 0
                && r.offset == 0
                && (1..=protocol::TLShareMaximumWriteBytes as u64).contains(&r.length)
        }
        _ => false,
    }
}
/// `r` as the share reads it back from a record: no entries past a BATCH's
/// count, and none for any other operation.
fn canonical_request(r: &CellRequest) -> CellRequest {
    let mut entries = [ReadBatchEntry::default(); BATCH];
    let count = r.entries().len();
    entries[..count].copy_from_slice(&r.entries[..count]);
    CellRequest { entries, ..*r }
}
fn sealed_cell_request(r: &CellRequest) -> [u8; CELL_REQUEST] {
    let mut bytes = [0; CELL_REQUEST];
    cell::encode_request(r, &mut bytes);
    bytes
}
/// What the share makes of a record, read field by field: a BATCH's count
/// of at most TLShareReadBatchMaximum, each counted entry's reserved word
/// zero and the slots past the count zero, and then the operation's rules.
fn cell_request_read(bytes: &[u8; CELL_REQUEST]) -> Option<CellRequest> {
    let mut r = CellRequest {
        operation: u32_at(bytes, 0),
        count: u32_at(bytes, 4),
        handle: u64_at(bytes, 8),
        offset: u64_at(bytes, 16),
        length: u64_at(bytes, 24),
        entries: [ReadBatchEntry::default(); BATCH],
    };
    // Only a BATCH has entries in the record; a WRITE's count names its table.
    let entries = if r.operation == protocol::TLShareCellOperationBatch {
        r.count as usize
    } else {
        0
    };
    for (index, slot) in bytes[CELL_ENTRIES..].chunks(ENTRY).enumerate() {
        if index < entries {
            if u32_at(slot, 20) != 0 {
                return None;
            }
            r.entries[index] = ReadBatchEntry {
                handle: u64_at(slot, 0),
                offset: u64_at(slot, 8),
                length: u32_at(slot, 16),
            };
        } else if slot.iter().any(|&byte| byte != 0) {
            return None;
        }
    }
    (entries <= BATCH && cell_request_taken(&r)).then_some(r)
}

crate::property::properties! {
    cases = 1024;

    /// A request header is taken exactly as its fields' rules say, on a
    /// primary lane and on an auxiliary one, with each field read from its
    /// own bytes; a header of any other length is refused.
    #[test]
    fn requests_follow_their_field_rules(
        fields in request_fields(),
        extra in 1..=8_usize,
        cut in any::<Index>(),
    ) {
        let bytes = fields.wire();
        for auxiliary in [false, true] {
            prop_assert_eq!(protocol::request(&bytes, auxiliary), fields.taken(auxiliary));
            prop_assert_eq!(protocol::request(&bytes[..cut.index(72)], auxiliary), None);
            let longer = [&bytes[..], &vec![0; extra]].concat();
            prop_assert_eq!(protocol::request(&longer, auxiliary), None);
        }
    }

    /// A data header decodes to the fields it was encoded from, matches
    /// exactly those, and is encoded into its first 40 bytes with the rest
    /// of its 64 zero and the bytes after it untouched.
    #[test]
    fn data_headers_round_trip(
        fields in (any::<u64>(), any::<u64>(), any::<u64>(), any::<u32>(), any::<u32>()),
        other in (0..4_usize, 1..=u64::MAX),
        fill in any::<u8>(),
        cut in any::<Index>(),
    ) {
        let (request, sequence, offset, length, checksum) = fields;
        let mut bytes = [fill; HEADER + 8];
        let mut sealed = DataHeader::new(request, sequence, offset, length);
        sealed.checksum = checksum;
        sealed.encode(&mut bytes);
        prop_assert_eq!(u32_at(&bytes, 40), sealed.flags);
        prop_assert!(bytes[44..HEADER].iter().all(|&b| b == 0));
        prop_assert!(bytes[HEADER..].iter().all(|&b| b == fill));
        let header = DataHeader::decode(&bytes).unwrap();
        prop_assert_eq!(
            (header.magic, header.version, header.request_id, header.sequence),
            (protocol::TLShareDataMagic as u32, VERSION, request, sequence)
        );
        prop_assert_eq!(
            (header.offset, header.length, header.checksum),
            (offset, length, checksum)
        );
        prop_assert!(header.matches(request, sequence, offset, length as usize));
        let mut expected = [request, sequence, offset, u64::from(length)];
        expected[other.0] ^= other.1;
        prop_assert!(!header.matches(expected[0], expected[1], expected[2], expected[3] as usize));
        prop_assert!(DataHeader::decode(&bytes[..cut.index(HEADER)]).is_none());
    }

    /// A valid cell header of each kind opens to itself and the link
    /// sequence it was sealed with, from its 64 bytes or from the cell they
    /// start, and never from fewer.
    #[test]
    fn valid_cell_headers_round_trip(
        h in valid_cell_header(),
        link_sequence in prop_oneof![Just(0), Just(1), Just(u32::MAX), any::<u32>()],
        rest in prop::collection::vec(any::<u8>(), 0..64),
        cut in any::<Index>(),
    ) {
        let bytes = sealed_cell_header(&h, link_sequence);
        let sealed = CellHeader { link_sequence, ..h };
        prop_assert_eq!(CellHeader::decode(&bytes, crc), Some(sealed));
        prop_assert_eq!(CellHeader::decode(&[&bytes[..], &rest].concat(), crc), Some(sealed));
        prop_assert_eq!(CellHeader::decode(&bytes[..cut.index(CELL_HEADER)], crc), None);
    }

    /// A cell header with fields changed opens exactly when its kind's
    /// rules take it.
    #[test]
    fn cell_headers_follow_their_kind_rules(
        h in valid_cell_header(),
        changes in prop::collection::vec(cell_change(), 0..4),
        link_sequence in any::<u32>(),
    ) {
        let mut h = CellHeader { link_sequence, ..h };
        for change in changes {
            change.apply(&mut h);
        }
        prop_assert_eq!(
            CellHeader::decode(&sealed_cell_header(&h, link_sequence), crc),
            cell_header_taken(&h).then_some(h)
        );
    }

    /// Bytes written anywhere in a sealed cell header, sealed again, give
    /// what the header's rules read from them; a flipped bit gives nothing.
    #[test]
    fn cell_headers_open_only_as_their_bytes_say(
        h in valid_cell_header(),
        link_sequence in any::<u32>(),
        writes in prop::collection::vec(
            (0..CELL_HEADER - 4, prop_oneof![Just(0_u8), Just(1), any::<u8>()]),
            1..4,
        ),
        bit in 0..CELL_HEADER * 8,
    ) {
        let bytes = sealed_cell_header(&h, link_sequence);
        let mut flipped = bytes;
        flipped[bit / 8] ^= 1 << (bit % 8);
        prop_assert_eq!(CellHeader::decode(&flipped, crc), None);
        let mut written = bytes;
        for (at, value) in writes {
            written[at] = value;
        }
        reseal(&mut written, CELL_HEADER);
        prop_assert_eq!(CellHeader::decode(&written, crc), cell_header_read(&written));
    }

    /// A DATA header over a payload under a full cell is flagged whatever
    /// the sender asks, with the payload's CRC-32, and its rules take it. A
    /// payload is intact for a header at the header's length only: unchanged
    /// when the header flags it, and under any change when it does not.
    #[test]
    fn cell_payloads_are_intact_as_their_headers_say(
        fields in (1..=u32::MAX, any::<u64>(), any::<u64>(), any::<u64>()),
        payload in prop::collection::vec(any::<u8>(), 1..256),
        always in any::<bool>(),
        change in (any::<Index>(), 1..=u8::MAX),
    ) {
        let (channel, request, sequence, offset) = fields;
        let h = CellHeader::data(channel, request, sequence, offset, &payload, always, crc);
        prop_assert_eq!(
            h,
            CellHeader {
                kind: protocol::TLShareCellKindData,
                channel,
                request,
                sequence,
                offset,
                payload: payload.len() as u32,
                flags: CHECKED,
                payload_sum: crc(&payload),
                ..CellHeader::default()
            }
        );
        prop_assert!(cell_header_taken(&h));
        prop_assert!(h.intact(&payload, crc));
        prop_assert!(!h.intact(&payload[1..], crc));
        prop_assert!(!h.intact(&[&payload[..], &[0]].concat(), crc));
        let mut changed = payload.clone();
        changed[change.0.index(payload.len())] ^= change.1;
        prop_assert!(!h.intact(&changed, crc));
        let unchecked = CellHeader { flags: 0, payload_sum: 0, ..h };
        prop_assert!(unchecked.intact(&changed, crc));
        prop_assert!(!unchecked.intact(&changed[1..], crc));
    }

    /// A valid request record of each operation opens to itself, and a
    /// record of any other length to nothing.
    #[test]
    fn valid_cell_requests_round_trip(
        r in valid_cell_request(),
        cut in any::<Index>(),
        extra in 1..=8_usize,
    ) {
        let bytes = sealed_cell_request(&r);
        prop_assert_eq!(cell::request(&bytes), Some(r));
        prop_assert_eq!(cell::request(&bytes[..cut.index(CELL_REQUEST)]), None);
        prop_assert_eq!(cell::request(&[&bytes[..], &vec![0; extra]].concat()), None);
    }

    /// A request record with fields changed opens exactly when its
    /// operation's rules take it, to the value with no entries past its
    /// count.
    #[test]
    fn cell_requests_follow_their_operations_rules(
        r in valid_cell_request(),
        changes in prop::collection::vec(cell_request_change(), 0..4),
    ) {
        let mut r = r;
        for change in changes {
            change.apply(&mut r);
        }
        prop_assert_eq!(
            cell::request(&sealed_cell_request(&r)),
            cell_request_taken(&r).then(|| canonical_request(&r))
        );
    }

    /// Bytes written anywhere in a request record give what the record's
    /// rules read from them, and never a panic.
    #[test]
    fn cell_request_records_open_only_as_their_bytes_say(
        r in valid_cell_request(),
        writes in prop::collection::vec(
            (0..CELL_REQUEST, prop_oneof![Just(0_u8), Just(1), any::<u8>()]),
            1..4,
        ),
        count in prop_oneof![0..=13_u32, any::<u32>()],
    ) {
        let mut written = sealed_cell_request(&r);
        for (at, value) in writes {
            written[at] = value;
        }
        prop_assert_eq!(cell::request(&written), cell_request_read(&written));
        put_u32(&mut written, 4, count);
        prop_assert_eq!(cell::request(&written), cell_request_read(&written));
    }

    /// A read's cells tile its range in order: full payloads from its
    /// offset and the rest in the last, one cell for each started 64 KiB,
    /// and none after.
    #[test]
    fn a_reads_cells_tile_its_range(
        length in prop_oneof![Just(1), Just(CELL), Just(CELL + 1), 1..=24 * PAYLOAD],
        offset in zero_or_any(),
        past in any::<u64>(),
    ) {
        let offset = offset.min(SIGNED - length);
        let count = length.div_ceil(CELL);
        prop_assert_eq!(cell::cells(length), count);
        let mut next = offset;
        for sequence in 0..count {
            let bytes = (offset + length - next).min(CELL) as u32;
            prop_assert_eq!(cell::read_cell(offset, length, sequence), Some((next, bytes)));
            next += u64::from(bytes);
        }
        prop_assert_eq!(next, offset + length);
        prop_assert_eq!(cell::read_cell(offset, length, count), None);
        prop_assert_eq!(cell::read_cell(offset, length, count.saturating_add(past)), None);
    }

    /// A write's first cell is its table, 16 bytes a range, and the cells
    /// after it tile its data in order from offset 0, and none after.
    #[test]
    fn a_writes_cells_are_its_table_then_its_data(
        count in prop_oneof![
            Just(1),
            Just(protocol::TLShareMaximumWriteExtents as usize),
            1..=protocol::TLShareMaximumWriteExtents as usize,
        ],
        length in prop_oneof![Just(1), Just(CELL), Just(CELL + 1), 1..=12 * PAYLOAD],
        past in any::<u64>(),
    ) {
        prop_assert_eq!(cell::write_cell(count, length, 0), Some((0, count as u32 * 16)));
        let cells = length.div_ceil(CELL);
        let mut next = 0;
        for sequence in 1..=cells {
            let bytes = (length - next).min(CELL) as u32;
            prop_assert_eq!(cell::write_cell(count, length, sequence), Some((next, bytes)));
            next += u64::from(bytes);
        }
        prop_assert_eq!(next, length);
        prop_assert_eq!(cell::write_cell(count, length, cells + 1), None);
        prop_assert_eq!(
            cell::write_cell(count, length, (cells + 1).saturating_add(past)),
            None
        );
    }

    /// A batch's cells are its entries' in order: each entry starts a new
    /// cell and tiles its own range, the sequence counts across them all,
    /// and none follows the last entry's.
    #[test]
    fn a_batchs_cells_tile_each_entry_in_order(
        entries in prop::collection::vec(valid_entry(), 1..=BATCH),
        past in any::<u64>(),
    ) {
        let mut sequence = 0;
        for (index, entry) in entries.iter().enumerate() {
            let length = u64::from(entry.length);
            let mut done = 0;
            while done < length {
                let bytes = (length - done).min(CELL) as u32;
                prop_assert_eq!(
                    cell::batch_cell(&entries, sequence),
                    Some((index, entry.offset + done, bytes))
                );
                done += u64::from(bytes);
                sequence += 1;
            }
        }
        let total: u64 = entries.iter().map(|entry| cell::cells(u64::from(entry.length))).sum();
        prop_assert_eq!(sequence, total);
        prop_assert_eq!(cell::batch_cell(&entries, total), None);
        prop_assert_eq!(cell::batch_cell(&entries, total.saturating_add(past)), None);
    }

    /// A path is taken exactly when it is at most TLShareMaximumPathBytes
    /// of components joined by '/', each 1 to NAME_MAX bytes, neither "."
    /// nor "..", with no NUL; or empty, where the root is allowed.
    #[test]
    fn relative_paths_are_bounded_components(
        components in prop_oneof![
            4 => prop::collection::vec(path_component(), 0..6),
            // Sixteen components of 254 bytes and one of 15 to 17: paths of
            // 4095 to 4097 bytes.
            1 => (15..=17_usize).prop_map(|last| {
                let mut components = vec![vec![b'a'; 254]; 16];
                components.push(vec![b'a'; last]);
                components
            }),
        ],
        allow_root in any::<bool>(),
    ) {
        let path = components.join(&b'/');
        let component = |part: &Vec<u8>| {
            (1..=protocol::NAME_MAX as usize).contains(&part.len())
                && part != b"."
                && part != b".."
                && !part.contains(&0)
        };
        let expected = path.len() <= protocol::TLShareMaximumPathBytes as usize
            && if path.is_empty() {
                allow_root
            } else {
                components.iter().all(component)
            };
        prop_assert_eq!(protocol::relative_path(&path, allow_root), expected);
    }

    /// A listing record is taken, at its whole length, exactly when it has
    /// the directory magic and its name is a nonempty UTF-8 component; every
    /// shorter record is refused, and records back to back walk to the end
    /// of the listing.
    #[test]
    fn listing_records_hold_one_component(
        names in prop::collection::vec(
            prop_oneof![
                4 => prop::collection::vec(name_byte(), 0..6),
                1 => prop::collection::vec(prop::sample::select(vec![b'a', b'/', b'.']), 0..4),
                1 => (250..=255_usize).prop_map(|length| vec![b'n'; length]),
            ],
            1..5,
        ),
        magic in prop_oneof![
            4 => Just(protocol::TLShareDirectoryMagic as u32),
            1 => any::<u32>(),
        ],
        fill in any::<u8>(),
    ) {
        let directory = magic == protocol::TLShareDirectoryMagic as u32;
        for name in &names {
            let record = listing(name, fill, magic);
            prop_assert_eq!(
                protocol::directory_entry(&record),
                (directory && listed(name)).then_some(record.len())
            );
            for length in 0..record.len() {
                prop_assert_eq!(protocol::directory_entry(&record[..length]), None);
            }
        }
        if directory && names.iter().all(|name| listed(name)) {
            let records: Vec<Vec<u8>> =
                names.iter().map(|name| listing(name, fill, magic)).collect();
            let listing = records.concat();
            let mut at = 0;
            for record in &records {
                prop_assert_eq!(protocol::directory_entry(&listing[at..]), Some(record.len()));
                at += record.len();
            }
            prop_assert_eq!(at, listing.len());
        }
    }

    /// A proof opens, with or without the nonce expected, exactly when its
    /// role is one the protocol names, its nonce is not zero and both its
    /// GIDs are valid; any changed byte, with the nonce expected, and any
    /// shorter or longer proof do not open.
    #[test]
    fn rdma_proofs_open_only_unchanged(
        role in prop_oneof![
            4 => 0..=protocol::TLShareRDMAProofAccepted as u32,
            1 => protocol::TLShareRDMAProofAccepted as u32 + 1..=u32::MAX,
        ],
        nonce in prop_oneof![
            4 => any::<[u8; 32]>().prop_map(|mut nonce| { nonce[31] |= 1; nonce }),
            1 => Just([0; 32]),
        ],
        client in gid(),
        server in gid(),
        change in (0..80_usize, 1..=u8::MAX),
        cut in any::<Index>(),
    ) {
        let proof = proof_of(role, &nonce, &client, &server);
        let open = |bytes: &[u8], nonce: Option<&[u8]>| {
            protocol::rdma_proof(bytes, role, nonce, &client, &server)
        };
        let opens = role <= protocol::TLShareRDMAProofAccepted as u32
            && nonce.iter().any(|&b| b != 0)
            && gid_valid(&client)
            && gid_valid(&server);
        prop_assert_eq!(open(&proof, Some(&nonce)), opens);
        prop_assert_eq!(open(&proof, None), opens);
        let mut changed = proof;
        changed[change.0] ^= change.1;
        prop_assert!(!open(&changed, Some(&nonce)));
        prop_assert!(!open(&proof[..cut.index(80)], None));
        prop_assert!(!open(&[&proof[..], &[0]].concat(), None));
    }
}
