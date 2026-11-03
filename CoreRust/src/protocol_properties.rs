//! Properties of the share protocol's records and frames. Each decoder takes
//! exactly what the protocol's rules, written out here field by field,
//! allow; a sealed frame opens to what was sealed; and no other length, no
//! flipped bit and no byte change the rules forbid gets a sealed frame past
//! its decoder. A frame under a CRC-32 is built from a valid value, changed,
//! and sealed again, since random bytes never pass the checksum.
use crate::{
    big_endian::{put_u32, put_u64, u32_at, u64_at},
    crc::checksum as crc,
    frame::DataHeader,
    protocol::{self, Downlink, ReadBatchEntry, Request, Uplink},
};
use proptest::{prelude::*, sample::Index};

const FRAME: usize = protocol::TLShareControlFrameBytes as usize;
const UPLINK: usize = size_of::<protocol::TLShareUplinkWire>();
const DOWNLINK: usize = size_of::<protocol::TLShareDownlinkWire>();
const RESPONSE: usize = size_of::<protocol::TLShareResponseWire>();
const REFUSAL: usize = size_of::<protocol::TLShareRefusalWire>();
const HEADER: usize = size_of::<protocol::TLShareDataHeader>();
const BATCH: usize = protocol::TLShareReadBatchMaximum as usize;
/// Where a batch's entries start in an uplink, and each entry's size.
const ENTRIES: usize = 80;
const ENTRY: usize = 24;
const VERSION: u32 = protocol::TLShareProtocolVersion as u32;
const PAYLOAD: u64 = protocol::TLSharePayloadBytes as u64;
const SIGNED: u64 = i64::MAX as u64;
const EBADMSG: u32 = libc::EBADMSG as u32;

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
    /// travels only on the RDMA uplink, paths of at most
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
/// A valid uplink of each kind, as encode_uplink writes it and uplink
/// returns it: the fields its kind does not use zero, and no entries past
/// its count.
fn valid_uplink() -> impl Strategy<Value = Uplink> {
    let nonzero = || any::<u64>().prop_map(|value| value.max(1));
    let batch = (
        any::<u64>(),
        zero_or_any(),
        nonzero(),
        prop::collection::vec(valid_entry(), 1..=BATCH),
    )
        .prop_map(|(sequence, ack_request, request, list)| {
            let mut entries = [ReadBatchEntry::default(); BATCH];
            entries[..list.len()].copy_from_slice(&list);
            Uplink {
                kind: protocol::TLShareUplinkBatch,
                sequence,
                ack_request,
                request,
                count: list.len(),
                entries,
                ..Uplink::default()
            }
        });
    let read = protocol::TLShareMaximumReadBytes as u64;
    let transfer = (
        any::<u64>(),
        nonzero(),
        nonzero(),
        prop_oneof![Just(1), Just(read), 1..=read],
    )
        .prop_flat_map(|(sequence, request, handle, length)| {
            (
                Just((sequence, request, handle, length)),
                prop_oneof![Just(SIGNED - length), 0..=SIGNED - length],
            )
        })
        .prop_map(|((sequence, request, handle, length), offset)| Uplink {
            kind: protocol::TLShareUplinkRead,
            sequence,
            request,
            handle,
            offset,
            length,
            ..Uplink::default()
        });
    let most = protocol::TLShareMaximumWriteBytes as u64;
    let extents = protocol::TLShareMaximumWriteExtents as usize;
    let write = (
        any::<u64>(),
        nonzero(),
        nonzero(),
        prop_oneof![Just(1), Just(extents), 1..=extents],
        prop_oneof![Just(1), Just(most), 1..=most],
    )
        .prop_map(|(sequence, request, handle, count, length)| Uplink {
            kind: protocol::TLShareUplinkWrite,
            sequence,
            request,
            handle,
            count,
            length,
            ..Uplink::default()
        });
    let acknowledgement = (
        any::<u64>(),
        nonzero(),
        any::<u64>(),
        prop::sample::select(vec![0, EBADMSG]),
    )
        .prop_map(|(sequence, ack_request, ack_next, ack_status)| Uplink {
            kind: protocol::TLShareUplinkReadAck,
            sequence,
            ack_request,
            ack_next,
            ack_status,
            ..Uplink::default()
        });
    prop_oneof![1 => batch, 1 => transfer, 1 => write, 1 => acknowledgement]
}
/// One field of an uplink set to a value its rules care about.
#[derive(Clone, Copy, Debug)]
enum UplinkChange {
    Kind(u32),
    Count(usize),
    AckRequest(u64),
    AckNext(u64),
    AckStatus(u32),
    Request(u64),
    Handle(u64),
    Range(u64, u64),
    EntryHandle(Index, u64),
    EntryRange(Index, u64, u32),
}
fn uplink_change() -> impl Strategy<Value = UplinkChange> {
    let read = protocol::TLShareMaximumReadBytes as u64;
    prop_oneof![
        1 => prop_oneof![0..=6_u32, any::<u32>()].prop_map(UplinkChange::Kind),
        1 => prop_oneof![
            0..=13_usize,
            Just(protocol::TLShareMaximumWriteExtents as usize),
            Just(protocol::TLShareMaximumWriteExtents as usize + 1),
            Just(usize::MAX),
        ]
        .prop_map(UplinkChange::Count),
        1 => zero_or_any().prop_map(UplinkChange::AckRequest),
        1 => zero_or_any().prop_map(UplinkChange::AckNext),
        1 => prop_oneof![Just(0), Just(EBADMSG), any::<u32>()].prop_map(UplinkChange::AckStatus),
        1 => zero_or_any().prop_map(UplinkChange::Request),
        1 => zero_or_any().prop_map(UplinkChange::Handle),
        3 => range(read).prop_map(|(offset, length)| UplinkChange::Range(offset, length)),
        1 => (any::<Index>(), zero_or_any())
            .prop_map(|(at, handle)| UplinkChange::EntryHandle(at, handle)),
        3 => (any::<Index>(), range(PAYLOAD)).prop_map(|(at, (offset, length))| {
            UplinkChange::EntryRange(at, offset, length as u32)
        }),
    ]
}
impl UplinkChange {
    fn apply(self, u: &mut Uplink) {
        match self {
            UplinkChange::Kind(kind) => u.kind = kind,
            UplinkChange::Count(count) => u.count = count,
            UplinkChange::AckRequest(value) => u.ack_request = value,
            UplinkChange::AckNext(value) => u.ack_next = value,
            UplinkChange::AckStatus(value) => u.ack_status = value,
            UplinkChange::Request(value) => u.request = value,
            UplinkChange::Handle(value) => u.handle = value,
            UplinkChange::Range(offset, length) => (u.offset, u.length) = (offset, length),
            UplinkChange::EntryHandle(at, handle) => u.entries[at.index(BATCH)].handle = handle,
            UplinkChange::EntryRange(at, offset, length) => {
                let entry = &mut u.entries[at.index(BATCH)];
                (entry.offset, entry.length) = (offset, length);
            }
        }
    }
}
/// Whether the share takes `u`, by its kind's rules: a BATCH of 1 to
/// TLShareReadBatchMaximum entries, each a nonzero handle and 1 byte to a
/// payload whose end is a signed offset, with a request and no range, no
/// next or status to acknowledge; a READ of no entries and nothing to
/// acknowledge, with a request and a nonzero handle's range of 1 byte to 1
/// GiB; a WRITE of a table of 1 to TLShareMaximumWriteExtents ranges and
/// nothing to acknowledge, with a request, a nonzero handle, no offset and
/// 1 byte to 1 GiB of data; a READ_ACK of no entries, no request and no
/// range that acknowledges a request with status 0 or EBADMSG. The sequence
/// is the server's to check.
fn uplink_taken(u: &Uplink) -> bool {
    let entry = |e: &ReadBatchEntry| {
        e.handle != 0
            && (1..=PAYLOAD).contains(&u64::from(e.length))
            && e.offset <= SIGNED - u64::from(e.length)
    };
    let transfer = |maximum: u64| {
        u.count == 0
            && u.ack_request == 0
            && u.ack_next == 0
            && u.ack_status == 0
            && u.request != 0
            && u.handle != 0
            && (1..=maximum).contains(&u.length)
            && u.offset <= SIGNED - u.length
    };
    let no_range = u.handle == 0 && u.offset == 0 && u.length == 0;
    match u.kind {
        protocol::TLShareUplinkBatch => {
            (1..=BATCH).contains(&u.count)
                && u.entries[..u.count].iter().all(entry)
                && u.ack_next == 0
                && u.ack_status == 0
                && u.request != 0
                && no_range
        }
        protocol::TLShareUplinkRead => transfer(protocol::TLShareMaximumReadBytes as u64),
        protocol::TLShareUplinkWrite => {
            (1..=protocol::TLShareMaximumWriteExtents as usize).contains(&u.count)
                && u.ack_request == 0
                && u.ack_next == 0
                && u.ack_status == 0
                && u.request != 0
                && u.handle != 0
                && u.offset == 0
                && (1..=protocol::TLShareMaximumWriteBytes as u64).contains(&u.length)
        }
        protocol::TLShareUplinkReadAck => {
            u.count == 0
                && u.ack_request != 0
                && (u.ack_status == 0 || u.ack_status == EBADMSG)
                && u.request == 0
                && no_range
        }
        _ => false,
    }
}
/// `u` as the share reads it back from a frame: no entries past a BATCH's
/// count, and none for any other kind.
fn canonical(u: &Uplink) -> Uplink {
    let mut entries = [ReadBatchEntry::default(); BATCH];
    let count = if u.kind == protocol::TLShareUplinkBatch {
        u.count.min(BATCH)
    } else {
        0
    };
    entries[..count].copy_from_slice(&u.entries[..count]);
    Uplink { entries, ..*u }
}
fn sealed_uplink(u: &Uplink) -> [u8; FRAME] {
    let mut frame = [0; FRAME];
    protocol::encode_uplink(u, &mut frame, crc);
    frame
}
/// What the share makes of a frame whose checksum is right and whose
/// padding is zero, read field by field: its magic and version, the two
/// reserved words zero, a count of at most TLShareReadBatchMaximum, each
/// counted entry's reserved word zero and the slots past the count zero,
/// and then the kind's rules.
fn uplink_read(frame: &[u8; FRAME]) -> Option<Uplink> {
    if u32_at(frame, 0) != protocol::TLShareUplinkMagic as u32
        || u32_at(frame, 4) != VERSION
        || u32_at(frame, 44) != 0
        || u32_at(frame, UPLINK - 8) != 0
    {
        return None;
    }
    let count = u32_at(frame, 12) as usize;
    let kind = u32_at(frame, 8);
    // Only a BATCH has entries in the frame; a WRITE's count names its table.
    let entries = if kind == protocol::TLShareUplinkBatch {
        count
    } else {
        0
    };
    let mut u = Uplink {
        kind: u32_at(frame, 8),
        count,
        sequence: u64_at(frame, 16),
        ack_request: u64_at(frame, 24),
        ack_next: u64_at(frame, 32),
        ack_status: u32_at(frame, 40),
        request: u64_at(frame, 48),
        handle: u64_at(frame, 56),
        offset: u64_at(frame, 64),
        length: u64_at(frame, 72),
        entries: [ReadBatchEntry::default(); BATCH],
    };
    for (index, slot) in frame[ENTRIES..ENTRIES + BATCH * ENTRY]
        .chunks(ENTRY)
        .enumerate()
    {
        if index < entries {
            if u32_at(slot, 20) != 0 {
                return None;
            }
            u.entries[index] = ReadBatchEntry {
                handle: u64_at(slot, 0),
                offset: u64_at(slot, 8),
                length: u32_at(slot, 16),
            };
        } else if slot.iter().any(|&byte| byte != 0) {
            return None;
        }
    }
    (entries <= BATCH && uplink_taken(&u)).then_some(u)
}

/// A FINAL's response record: its magic and version, `status`, the
/// request, the handle and the transferred bytes at their offsets, and
/// `fill` elsewhere.
fn response(status: u32, request: u64, handle: u64, transferred: u64, fill: u8) -> [u8; RESPONSE] {
    let mut r = [fill; RESPONSE];
    put_u32(&mut r, 0, protocol::TLShareResponseMagic as u32);
    put_u32(&mut r, 4, VERSION);
    put_u32(&mut r, 8, status);
    put_u64(&mut r, 16, request);
    put_u64(&mut r, 24, handle);
    put_u64(&mut r, 40, transferred);
    r
}
fn valid_downlink() -> impl Strategy<Value = Downlink> {
    let window = (
        any::<u64>(),
        any::<u64>(),
        prop::sample::select(vec![0, EBADMSG]),
    )
        .prop_map(|(request, next, status)| Downlink::window(request, next, status));
    let status = prop_oneof![
        Just(0_u32),
        Just(1),
        Just(i32::MAX as u32),
        0..=i32::MAX as u32
    ];
    let last = (
        any::<u64>(),
        status,
        any::<u64>(),
        any::<u64>(),
        any::<u8>(),
    )
        .prop_map(|(request, status, handle, transferred, fill)| {
            Downlink::last(
                request,
                false,
                response(status, request, handle, transferred, fill),
            )
        });
    let refused =
        (any::<u64>(), 1..=i32::MAX as u32, any::<u8>()).prop_map(|(request, status, fill)| {
            Downlink::last(request, true, response(status, request, 0, 0, fill))
        });
    prop_oneof![window, last, refused]
}
/// One field of a downlink, or of a FINAL's response, set to a value its
/// rules care about.
#[derive(Clone, Copy, Debug)]
enum DownlinkChange {
    Kind(u32),
    Flags(u32),
    Request(u64),
    Next(u64),
    Status(u32),
    /// The status of the frame and of its response, alike.
    Echoed(u32),
    /// A word or a long of the response, at its offset.
    ResponseWord(usize, u32),
    ResponseLong(usize, u64),
    ResponseByte(Index, u8),
}
fn downlink_change() -> impl Strategy<Value = DownlinkChange> {
    let status = || {
        prop_oneof![
            Just(0_u32),
            Just(EBADMSG),
            Just(i32::MAX as u32),
            Just(1 << 31),
            any::<u32>()
        ]
    };
    prop_oneof![
        prop_oneof![0..=3_u32, any::<u32>()].prop_map(DownlinkChange::Kind),
        prop_oneof![0..=2_u32, any::<u32>()].prop_map(DownlinkChange::Flags),
        zero_or_any().prop_map(DownlinkChange::Request),
        zero_or_any().prop_map(DownlinkChange::Next),
        status().prop_map(DownlinkChange::Status),
        status().prop_map(DownlinkChange::Echoed),
        (prop::sample::select(vec![0_usize, 4, 8]), any::<u32>())
            .prop_map(|(at, value)| DownlinkChange::ResponseWord(at, value)),
        (prop::sample::select(vec![16_usize, 24, 40]), zero_or_any())
            .prop_map(|(at, value)| DownlinkChange::ResponseLong(at, value)),
        (any::<Index>(), any::<u8>())
            .prop_map(|(at, value)| DownlinkChange::ResponseByte(at, value)),
    ]
}
impl DownlinkChange {
    fn apply(self, d: &mut Downlink) {
        match self {
            DownlinkChange::Kind(kind) => d.kind = kind,
            DownlinkChange::Flags(flags) => d.flags = flags,
            DownlinkChange::Request(request) => d.request = request,
            DownlinkChange::Next(next) => d.next = next,
            DownlinkChange::Status(status) => d.status = status,
            DownlinkChange::Echoed(status) => {
                d.status = status;
                put_u32(&mut d.response, 8, status);
            }
            DownlinkChange::ResponseWord(at, value) => put_u32(&mut d.response, at, value),
            DownlinkChange::ResponseLong(at, value) => put_u64(&mut d.response, at, value),
            DownlinkChange::ResponseByte(at, value) => d.response[at.index(RESPONSE)] = value,
        }
    }
}
/// Whether the client takes `d` as the answer to the write `request`: a
/// WINDOW_ACK without flags or response, with status 0 or EBADMSG; or a
/// FINAL, plain or refused, with no next message, a status no larger than
/// i32::MAX, and a response with its magic and version for the same
/// request and status, where a refusal has a nonzero status and no handle
/// or transferred bytes.
fn downlink_taken(d: &Downlink, request: u64) -> bool {
    let r = &d.response;
    let refused = d.flags == protocol::TLShareDownlinkRefused as u32;
    d.request == request
        && match d.kind {
            protocol::TLShareDownlinkWindowAck => {
                d.flags == 0 && (d.status == 0 || d.status == EBADMSG) && r.iter().all(|&b| b == 0)
            }
            protocol::TLShareDownlinkFinal => {
                (d.flags == 0 || refused)
                    && d.next == 0
                    && d.status <= i32::MAX as u32
                    && u32_at(r, 0) == protocol::TLShareResponseMagic as u32
                    && u32_at(r, 4) == VERSION
                    && u32_at(r, 8) == d.status
                    && u64_at(r, 16) == request
                    && (!refused || (d.status != 0 && u64_at(r, 24) == 0 && u64_at(r, 40) == 0))
            }
            _ => false,
        }
}
fn sealed_downlink(d: &Downlink) -> [u8; FRAME] {
    let mut frame = [0; FRAME];
    protocol::encode_downlink(d, &mut frame, crc);
    frame
}
/// What the client makes of a frame whose checksum is right and whose
/// padding is zero, read field by field: its magic and version, the two
/// reserved words zero, and then the kind's rules.
fn downlink_read(frame: &[u8; FRAME], request: u64) -> Option<Downlink> {
    let d = Downlink {
        kind: u32_at(frame, 8),
        flags: u32_at(frame, 12),
        request: u64_at(frame, 16),
        next: u64_at(frame, 24),
        status: u32_at(frame, 32),
        response: frame[40..40 + RESPONSE].try_into().unwrap(),
    };
    (u32_at(frame, 0) == protocol::TLShareDownlinkMagic as u32
        && u32_at(frame, 4) == VERSION
        && u32_at(frame, 36) == 0
        && u32_at(frame, DOWNLINK - 8) == 0
        && downlink_taken(&d, request))
    .then_some(d)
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

    /// A valid uplink of each kind opens to itself, with zero padding after
    /// its record.
    #[test]
    fn valid_uplinks_round_trip(u in valid_uplink()) {
        let frame = sealed_uplink(&u);
        prop_assert!(frame[UPLINK..].iter().all(|&b| b == 0));
        prop_assert_eq!(protocol::uplink(&frame, crc), Some(u));
    }

    /// An uplink with fields changed opens exactly when its kind's rules
    /// take it, to the value with no entries past its count.
    #[test]
    fn uplinks_follow_their_kind_rules(
        u in valid_uplink(),
        changes in prop::collection::vec(uplink_change(), 0..4),
    ) {
        let mut u = u;
        for change in changes {
            change.apply(&mut u);
        }
        prop_assert_eq!(
            protocol::uplink(&sealed_uplink(&u), crc),
            uplink_taken(&u).then(|| canonical(&u))
        );
    }

    /// Bytes written anywhere in a sealed uplink's record, sealed again,
    /// give what the record's rules read from them; a flipped bit, nonzero
    /// padding and any other length give nothing.
    #[test]
    fn uplink_frames_open_only_as_their_bytes_say(
        u in valid_uplink(),
        writes in prop::collection::vec(
            (0..UPLINK - 4, prop_oneof![Just(0_u8), Just(1), any::<u8>()]),
            1..4,
        ),
        bit in 0..FRAME * 8,
        pad in UPLINK..FRAME,
        cut in any::<Index>(),
        extra in 1..=8_usize,
    ) {
        let frame = sealed_uplink(&u);
        let mut flipped = frame;
        flipped[bit / 8] ^= 1 << (bit % 8);
        prop_assert_eq!(protocol::uplink(&flipped, crc), None);
        let mut padded = frame;
        padded[pad] = 1;
        prop_assert_eq!(protocol::uplink(&padded, crc), None);
        prop_assert_eq!(protocol::uplink(&frame[..cut.index(FRAME)], crc), None);
        prop_assert_eq!(protocol::uplink(&[&frame[..], &vec![0; extra]].concat(), crc), None);
        let mut written = frame;
        for (at, value) in writes {
            written[at] = value;
        }
        reseal(&mut written, UPLINK);
        prop_assert_eq!(protocol::uplink(&written, crc), uplink_read(&written));
    }

    /// Any record bytes under the uplink magic and version, with the
    /// reserved words zero and sealed, give what the record's rules read
    /// from them, and never a panic.
    #[test]
    fn sealed_uplink_records_of_any_bytes_open_as_their_bytes_say(
        record in prop::collection::vec(any::<u8>(), UPLINK - 12),
        count in prop_oneof![0..=13_u32, any::<u32>()],
    ) {
        let mut frame = [0; FRAME];
        put_u32(&mut frame, 0, protocol::TLShareUplinkMagic as u32);
        put_u32(&mut frame, 4, VERSION);
        frame[8..UPLINK - 4].copy_from_slice(&record);
        put_u32(&mut frame, 12, count);
        put_u32(&mut frame, 44, 0);
        put_u32(&mut frame, UPLINK - 8, 0);
        reseal(&mut frame, UPLINK);
        prop_assert_eq!(protocol::uplink(&frame, crc), uplink_read(&frame));
    }

    /// A valid downlink opens to itself for its own request and to nothing
    /// for any other.
    #[test]
    fn valid_downlinks_round_trip(d in valid_downlink(), other in any::<u64>()) {
        let frame = sealed_downlink(&d);
        prop_assert!(frame[DOWNLINK..].iter().all(|&b| b == 0));
        prop_assert_eq!(protocol::downlink(&frame, d.request, crc), Some(d));
        if other != d.request {
            prop_assert_eq!(protocol::downlink(&frame, other, crc), None);
        }
    }

    /// A downlink with fields changed opens exactly when its kind's rules
    /// take it for the request.
    #[test]
    fn downlinks_follow_their_kind_rules(
        d in valid_downlink(),
        changes in prop::collection::vec(downlink_change(), 0..4),
    ) {
        let mut d = d;
        let request = d.request;
        for change in changes {
            change.apply(&mut d);
        }
        prop_assert_eq!(
            protocol::downlink(&sealed_downlink(&d), request, crc),
            downlink_taken(&d, request).then_some(d)
        );
    }

    /// Bytes written anywhere in a sealed downlink's record, sealed again,
    /// give what the record's rules read from them; a flipped bit, nonzero
    /// padding and any other length give nothing.
    #[test]
    fn downlink_frames_open_only_as_their_bytes_say(
        d in valid_downlink(),
        writes in prop::collection::vec(
            (0..DOWNLINK - 4, prop_oneof![Just(0_u8), Just(1), any::<u8>()]),
            1..4,
        ),
        bit in 0..FRAME * 8,
        pad in DOWNLINK..FRAME,
        cut in any::<Index>(),
        extra in 1..=8_usize,
    ) {
        let frame = sealed_downlink(&d);
        let mut flipped = frame;
        flipped[bit / 8] ^= 1 << (bit % 8);
        prop_assert_eq!(protocol::downlink(&flipped, d.request, crc), None);
        let mut padded = frame;
        padded[pad] = 1;
        prop_assert_eq!(protocol::downlink(&padded, d.request, crc), None);
        prop_assert_eq!(protocol::downlink(&frame[..cut.index(FRAME)], d.request, crc), None);
        prop_assert_eq!(
            protocol::downlink(&[&frame[..], &vec![0; extra]].concat(), d.request, crc),
            None
        );
        let mut written = frame;
        for (at, value) in writes {
            written[at] = value;
        }
        reseal(&mut written, DOWNLINK);
        prop_assert_eq!(
            protocol::downlink(&written, d.request, crc),
            downlink_read(&written, d.request)
        );
    }

    /// A refusal opens to its status for the receive it was sent into, with
    /// whatever payload follows its header, and to nothing for another
    /// request, sequence, offset or length, a status of 0 or past i32::MAX,
    /// another magic or version or a nonzero reserved byte under a matching
    /// checksum, a flipped bit or a shorter header.
    #[test]
    fn refusals_open_only_for_their_receive(
        fields in (any::<u64>(), any::<u64>(), any::<u64>(), any::<u32>()),
        status in prop_oneof![Just(1_u32), Just(i32::MAX as u32), 1..=i32::MAX as u32],
        bad in prop_oneof![Just(0_u32), Just(1 << 31), (1 << 31)..=u32::MAX],
        other in (0..4_usize, 1..=u64::MAX),
        identity in (prop::sample::select(vec![0_usize, 4]), 1..=u32::MAX),
        reserved in (40..REFUSAL - 4, 1..=u8::MAX),
        bit in 0..REFUSAL * 8,
        cut in any::<Index>(),
        payload in prop::collection::vec(any::<u8>(), 0..64),
    ) {
        let (request, sequence, offset, length) = fields;
        let encoded = |status| {
            let mut header = [0; REFUSAL];
            protocol::encode_refusal(&mut header, request, sequence, offset, length, status, crc);
            header
        };
        let header = encoded(status);
        let open = |header: &[u8]| {
            protocol::refusal(header, request, sequence, offset, length, crc)
        };
        prop_assert_eq!(open(&header), Some(status as i32));
        prop_assert_eq!(open(&[&header[..], &payload].concat()), Some(status as i32));
        prop_assert_eq!(open(&encoded(bad)), None);
        let mut expected = (request, sequence, offset, length);
        match other.0 {
            0 => expected.0 ^= other.1,
            1 => expected.1 ^= other.1,
            2 => expected.2 ^= other.1,
            _ => expected.3 ^= (other.1 as u32).max(1),
        }
        prop_assert_eq!(
            protocol::refusal(&header, expected.0, expected.1, expected.2, expected.3, crc),
            None
        );
        let mut changed = header;
        put_u32(&mut changed, identity.0, u32_at(&header, identity.0) ^ identity.1);
        reseal(&mut changed, REFUSAL);
        prop_assert_eq!(open(&changed), None);
        let mut changed = header;
        changed[reserved.0] = reserved.1;
        reseal(&mut changed, REFUSAL);
        prop_assert_eq!(open(&changed), None);
        let mut flipped = header;
        flipped[bit / 8] ^= 1 << (bit % 8);
        prop_assert_eq!(open(&flipped), None);
        prop_assert_eq!(open(&header[..cut.index(REFUSAL)]), None);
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
