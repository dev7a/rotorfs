//! The cell codec case by case: a header of each kind opens to itself and to
//! nothing after any one-bit flip, a field its kind does not use must be
//! zero, the payload check follows the data header's rule, a request record
//! follows its operation's rules, and a request's cells tile its data.
//! protocol_properties.rs holds the same codec to its rules over drawn
//! values.
use super::*;
use crate::crc::checksum as crc;

const CHANNEL: u32 = 7;
const ID: u64 = 0x0102_0304_0506_0708;
const FULL: usize = PAYLOAD as usize;
const MIB: u64 = 1024 * 1024;
const EBADMSG: u32 = libc::EBADMSG as u32;

fn sealed(header: &Header, link_sequence: u32) -> [u8; HEADER] {
    let mut bytes = [0xee; HEADER];
    header.seal(link_sequence, &mut bytes, crc);
    bytes
}
/// What a receiver takes `header` for, sealed as the sender's ninth cell.
fn opened(header: &Header) -> Option<Header> {
    Header::decode(&sealed(header, 9), crc)
}
/// The first full DATA cell of request ID whose payload the rule draws for
/// a check, or leaves unchecked.
fn full_sequence(drawn: bool) -> u64 {
    (0..)
        .find(|&sequence| required(ID, sequence, FULL as u32) == drawn)
        .unwrap()
}
fn read_request() -> Request {
    Request {
        operation: TLShareCellOperationRead,
        handle: 5,
        offset: 3 * MIB,
        length: 24 * MIB,
        ..Request::default()
    }
}
fn write_request() -> Request {
    Request {
        operation: TLShareCellOperationWrite,
        count: 2,
        handle: 5,
        length: 12 * MIB,
        ..Request::default()
    }
}
fn batch_request(count: usize) -> Request {
    let mut entries = [ReadBatchEntry::default(); BATCH];
    for (index, entry) in entries[..count].iter_mut().enumerate() {
        *entry = ReadBatchEntry {
            handle: 5 + index as u64,
            offset: index as u64 * MIB,
            length: 16 * 1024,
        };
    }
    Request {
        operation: TLShareCellOperationBatch,
        count: count as u32,
        entries,
        ..Request::default()
    }
}
fn record(r: &Request) -> [u8; REQUEST] {
    let mut bytes = [0xee; REQUEST];
    encode_request(r, &mut bytes);
    bytes
}

fn request_header() -> Header {
    Header {
        kind: TLShareCellKindRequest,
        ..Header::data(CHANNEL, ID, 0, 0, &record(&read_request()), false, crc)
    }
}
fn data_header() -> Header {
    Header::data(CHANNEL, ID, 3, 3 * PAYLOAD, &[5; 100], false, crc)
}
fn ack_header() -> Header {
    Header {
        kind: TLShareCellKindAck,
        channel: CHANNEL,
        request: ID,
        sequence: 192,
        status: EBADMSG,
        ..Header::default()
    }
}
/// A refused write's FINAL, with its response.
fn final_header() -> Header {
    let header = Header::data(CHANNEL, ID, 0, 0, &[9; RESPONSE], false, crc);
    Header {
        kind: TLShareCellKindFinal,
        flags: header.flags | REFUSED,
        status: libc::ENOSPC as u32,
        ..header
    }
}
/// A refused read's FINAL, with no payload.
fn refusal_header() -> Header {
    Header {
        kind: TLShareCellKindFinal,
        channel: CHANNEL,
        request: ID,
        flags: REFUSED,
        status: libc::EACCES as u32,
        ..Header::default()
    }
}
/// A client's CANCEL of a request: a header alone.
fn cancel_header() -> Header {
    Header {
        kind: TLShareCellKindCancel,
        channel: CHANNEL,
        request: ID,
        ..Header::default()
    }
}
/// A valid header of each kind, a full DATA cell with and without its
/// payload check among them.
fn headers() -> Vec<Header> {
    let full = vec![5; FULL];
    let unchecked = full_sequence(false);
    vec![
        request_header(),
        data_header(),
        Header::data(
            CHANNEL,
            ID,
            unchecked,
            unchecked * PAYLOAD,
            &full,
            false,
            crc,
        ),
        Header::data(
            CHANNEL,
            ID,
            unchecked,
            unchecked * PAYLOAD,
            &full,
            true,
            crc,
        ),
        ack_header(),
        Header {
            status: 0,
            ..ack_header()
        },
        final_header(),
        Header {
            flags: CHECKED,
            status: 0,
            ..final_header()
        },
        refusal_header(),
        cancel_header(),
    ]
}

/// A sealed header opens to what was sealed and the link sequence it was
/// sealed with, from its 64 bytes or from the cell they start, and never
/// from fewer.
#[test]
fn headers_of_every_kind_open_to_themselves() {
    for header in headers() {
        for link_sequence in [0, 1, 9, u32::MAX] {
            let bytes = sealed(&header, link_sequence);
            let expected = Header {
                link_sequence,
                ..header
            };
            assert_eq!(Header::decode(&bytes, crc), Some(expected));
            let cell = [&bytes[..], &[0xee; 100]].concat();
            assert_eq!(Header::decode(&cell, crc), Some(expected));
            for cut in 0..HEADER {
                assert_eq!(Header::decode(&bytes[..cut], crc), None, "{cut} bytes");
            }
        }
    }
}

/// The header's checksum covers every byte before it, so no one-bit flip of
/// a sealed header, its checksum included, opens.
#[test]
fn every_one_bit_flip_of_a_header_is_rejected() {
    for header in headers() {
        let bytes = sealed(&header, 9);
        for bit in 0..HEADER * 8 {
            let mut flipped = bytes;
            flipped[bit / 8] ^= 1 << (bit % 8);
            assert_eq!(Header::decode(&flipped, crc), None, "{header:?} bit {bit}");
        }
    }
}

/// A header sealed under another magic or version does not open, whatever
/// its checksum.
#[test]
fn a_header_names_the_cell_magic_and_the_share_version() {
    let version = TLShareProtocolVersion as u32;
    for (at, value) in [
        (0, protocol::TLShareDataMagic as u32),
        (0, protocol::TLShareConfigMagic as u32),
        (0, 0),
        (4, version - 1),
        (4, version + 1),
        (4, 0),
    ] {
        let mut bytes = sealed(&data_header(), 9);
        put_u32(&mut bytes, at, value);
        let checksum = crc(&bytes[..CHECKSUM]);
        put_u32(&mut bytes, CHECKSUM, checksum);
        assert_eq!(Header::decode(&bytes, crc), None, "{value:#x} at {at}");
    }
    assert_eq!(TLShareCellMagic.to_be_bytes(), *b"TLSL");
}

/// Each change leaves a correctly sealed header that its kind's rules
/// refuse: a field the kind does not use, a payload of a length the kind
/// does not carry, a status it cannot have, or a flag it cannot say.
#[test]
fn fields_a_kind_does_not_use_are_zero() {
    type Change = fn(&mut Header);
    let any_kind: [Change; 6] = [
        |h| h.channel = 0,
        |h| h.kind = 0,
        |h| h.kind = 6,
        |h| h.kind = u32::MAX,
        |h| h.flags |= 4,
        |h| h.flags |= 1 << 31,
    ];
    let request: [Change; 8] = [
        |h| h.sequence = 1,
        |h| h.offset = 1,
        |h| h.status = EBADMSG,
        |h| h.flags |= REFUSED,
        |h| h.payload = REQUEST as u32 - 1,
        |h| h.payload = REQUEST as u32 + 1,
        |h| h.payload = RESPONSE as u32,
        |h| (h.payload, h.flags, h.payload_sum) = (0, 0, 0),
    ];
    let data: [Change; 5] = [
        |h| h.status = EBADMSG,
        |h| h.flags |= REFUSED,
        |h| h.payload = FULL as u32 + 1,
        |h| h.payload = u32::MAX,
        |h| (h.payload, h.flags, h.payload_sum) = (0, 0, 0),
    ];
    let ack: [Change; 8] = [
        |h| h.offset = 1,
        |h| h.flags = REFUSED,
        |h| h.flags = CHECKED,
        |h| h.payload_sum = 1,
        |h| h.status = libc::EIO as u32,
        |h| h.status = u32::MAX,
        |h| (h.payload, h.flags) = (1, CHECKED),
        |h| (h.payload, h.flags) = (RESPONSE as u32, CHECKED),
    ];
    let last: [Change; 7] = [
        |h| h.sequence = 1,
        |h| h.offset = 1,
        |h| h.status = 0,
        |h| h.status = i32::MAX as u32 + 1,
        |h| h.payload = RESPONSE as u32 - 1,
        |h| h.payload = RESPONSE as u32 + 1,
        |h| h.payload = REQUEST as u32,
    ];
    let refusal: [Change; 4] = [
        |h| h.status = 0,
        |h| h.flags = REFUSED | CHECKED,
        |h| h.payload_sum = 1,
        |h| (h.payload, h.flags) = (1, REFUSED | CHECKED),
    ];
    // A CANCEL is a header alone: any payload, and any field but the
    // request it names, refuses it.
    let cancel: [Change; 11] = [
        |h| h.sequence = 1,
        |h| h.offset = 1,
        |h| h.status = libc::ECANCELED as u32,
        |h| h.status = EBADMSG,
        |h| h.flags = REFUSED,
        |h| h.flags = CHECKED,
        |h| h.payload_sum = 1,
        |h| (h.payload, h.flags) = (1, CHECKED),
        |h| (h.payload, h.flags) = (REQUEST as u32, CHECKED),
        |h| (h.payload, h.flags) = (RESPONSE as u32, CHECKED),
        |h| (h.payload, h.flags) = (FULL as u32, CHECKED),
    ];
    let kinds: [(Header, &[Change]); 6] = [
        (request_header(), &request),
        (data_header(), &data),
        (ack_header(), &ack),
        (final_header(), &last),
        (refusal_header(), &refusal),
        (cancel_header(), &cancel),
    ];
    for (header, changes) in kinds {
        assert!(opened(&header).is_some());
        for (index, change) in any_kind.iter().chain(changes).enumerate() {
            let mut changed = header;
            change(&mut changed);
            assert_eq!(opened(&changed), None, "{header:?} change {index}");
        }
    }
    // A FINAL that is not refused carries any status, and one with no
    // payload any errno.
    for (flags, status) in [(0, 0), (0, libc::EIO as u32), (REFUSED, i32::MAX as u32)] {
        let plain = Header {
            flags,
            status,
            ..refusal_header()
        };
        assert!(opened(&plain).is_some(), "flags {flags} status {status}");
    }
    // A CANCEL names any request on any channel but 0.
    for (channel, request) in [(1, 0), (u32::MAX, u64::MAX)] {
        let named = Header {
            channel,
            request,
            ..cancel_header()
        };
        assert!(
            opened(&named).is_some(),
            "channel {channel} request {request}"
        );
    }
    // Each kind keeps its own rules under another's number: no header of
    // another kind is a CANCEL once its kind says so.
    for header in [
        request_header(),
        data_header(),
        ack_header(),
        final_header(),
        refusal_header(),
    ] {
        let renamed = Header {
            kind: TLShareCellKindCancel,
            ..header
        };
        assert_eq!(opened(&renamed), None, "{header:?}");
    }
}

/// A payload under a full cell is always checked and a full one where the
/// rule draws it or the sender asks; a header that drops a check the rule
/// draws, or carries a sum without the flag, does not open; and a payload
/// is intact at its header's length, under its sum where it is flagged.
#[test]
fn the_payload_check_follows_the_rule() {
    let full = vec![5_u8; FULL];
    let mut damaged = full.clone();
    damaged[FULL / 2] ^= 1;
    let small = data_header();
    assert_eq!((small.flags, small.payload_sum), (CHECKED, crc(&[5; 100])));
    assert!(small.intact(&[5; 100], crc));
    assert!(!small.intact(&[5; 99], crc) && !small.intact(&[5; 101], crc));
    let mut wrong = [5; 100];
    wrong[99] ^= 0x80;
    assert!(!small.intact(&wrong, crc));
    for length in [1, FULL - 1] {
        let header = Header::data(
            CHANNEL,
            ID,
            full_sequence(false),
            0,
            &full[..length],
            false,
            crc,
        );
        assert_eq!(header.flags, CHECKED, "{length} bytes");
        let dropped = Header {
            flags: 0,
            payload_sum: 0,
            ..header
        };
        assert_eq!(opened(&dropped), None, "{length} bytes");
    }

    let unchecked = Header::data(CHANNEL, ID, full_sequence(false), 0, &full, false, crc);
    assert_eq!((unchecked.flags, unchecked.payload_sum), (0, 0));
    assert!(opened(&unchecked).is_some());
    assert!(unchecked.intact(&full, crc) && unchecked.intact(&damaged, crc));
    assert!(!unchecked.intact(&full[1..], crc));
    let summed = Header {
        payload_sum: crc(&full),
        ..unchecked
    };
    assert_eq!(opened(&summed), None);
    let always = Header::data(CHANNEL, ID, full_sequence(false), 0, &full, true, crc);
    assert_eq!((always.flags, always.payload_sum), (CHECKED, crc(&full)));
    assert!(opened(&always).is_some());
    assert!(always.intact(&full, crc) && !always.intact(&damaged, crc));

    let drawn = Header::data(CHANNEL, ID, full_sequence(true), 0, &full, false, crc);
    assert_eq!((drawn.flags, drawn.payload_sum), (CHECKED, crc(&full)));
    assert!(opened(&drawn).is_some());
    let dropped = Header {
        flags: 0,
        payload_sum: 0,
        ..drawn
    };
    assert_eq!(opened(&dropped), None);

    // No payload, no check, whatever the sender asks.
    let empty = Header::data(CHANNEL, ID, 0, 0, &[], true, crc);
    assert_eq!((empty.payload, empty.flags, empty.payload_sum), (0, 0, 0));
}

/// A record of each operation opens to itself, entries past a batch's count
/// and entries of a read or a write are never written, and a record of any
/// other length opens to nothing.
#[test]
fn requests_of_each_operation_open_to_themselves() {
    let most = |operation, count, length| Request {
        operation,
        count,
        handle: u64::MAX,
        offset: 0,
        length,
        ..Request::default()
    };
    for r in [
        batch_request(1),
        batch_request(BATCH),
        read_request(),
        Request {
            offset: i64::MAX as u64 - 1,
            length: 1,
            ..read_request()
        },
        most(TLShareCellOperationRead, 0, TLShareMaximumReadBytes as u64),
        write_request(),
        most(
            TLShareCellOperationWrite,
            TLShareMaximumWriteExtents as u32,
            TLShareMaximumWriteBytes as u64,
        ),
    ] {
        let bytes = record(&r);
        assert_eq!(request(&bytes), Some(r));
        for cut in 0..REQUEST {
            assert_eq!(request(&bytes[..cut]), None, "{cut} bytes");
        }
        assert_eq!(request(&[&bytes[..], &[0]].concat()), None);
        // The entries a record does not use stay out of it.
        let mut stray = r;
        for entry in &mut stray.entries[r.entries().len()..] {
            entry.handle = 9;
        }
        assert_eq!(record(&stray), bytes);
    }
}

/// Each change leaves a record its operation's rules refuse.
#[test]
fn requests_follow_their_operations_rules() {
    type Change = fn(&mut Request);
    let batch: [Change; 11] = [
        |r| r.count = 0,
        |r| r.count = BATCH as u32 + 1,
        |r| r.count = u32::MAX,
        |r| r.handle = 1,
        |r| r.offset = 1,
        |r| r.length = 1,
        |r| r.entries[1].handle = 0,
        |r| r.entries[1].length = 0,
        |r| r.entries[1].length = protocol::TLSharePayloadBytes as u32 + 1,
        |r| r.entries[1].offset = i64::MAX as u64 - r.entries[1].length as u64 + 1,
        |r| r.operation = 4,
    ];
    let read: [Change; 7] = [
        |r| r.count = 1,
        |r| r.handle = 0,
        |r| r.length = 0,
        |r| r.length = TLShareMaximumReadBytes as u64 + 1,
        |r| r.offset = i64::MAX as u64 - r.length + 1,
        |r| r.offset = u64::MAX,
        |r| r.operation = 0,
    ];
    let write: [Change; 7] = [
        |r| r.count = 0,
        |r| r.count = TLShareMaximumWriteExtents as u32 + 1,
        |r| r.handle = 0,
        |r| r.offset = 1,
        |r| r.length = 0,
        |r| r.length = TLShareMaximumWriteBytes as u64 + 1,
        |r| r.operation = u32::MAX,
    ];
    let operations: [(Request, &[Change]); 3] = [
        (batch_request(3), &batch),
        (read_request(), &read),
        (write_request(), &write),
    ];
    for (r, changes) in operations {
        assert_eq!(request(&record(&r)), Some(r));
        for (index, change) in changes.iter().enumerate() {
            let mut changed = r;
            change(&mut changed);
            assert_eq!(request(&record(&changed)), None, "{r:?} change {index}");
        }
        // An entry's reserved word, and every byte of an entry the record
        // does not use, is zero.
        let used = r.entries().len();
        for at in (0..used)
            .map(|index| ENTRIES + index * ENTRY + 20)
            .chain([ENTRIES + used * ENTRY, REQUEST - 1])
        {
            let mut bytes = record(&r);
            bytes[at] = 1;
            assert_eq!(request(&bytes), None, "{r:?} byte {at}");
        }
    }
}

/// A range takes a cell for each full payload and one for the rest: one
/// cell at 1 byte and at 64 KiB, two at 64 KiB and 1 byte.
#[test]
fn a_range_takes_a_cell_per_payload_and_one_for_the_rest() {
    let full = FULL as u32;
    for (length, count) in [
        (0, 0),
        (1, 1),
        (PAYLOAD - 1, 1),
        (PAYLOAD, 1),
        (PAYLOAD + 1, 2),
        (MIB, 16),
        (12 * MIB, 192),
        (TLShareMaximumReadBytes as u64, 16 * 1024),
    ] {
        assert_eq!(cells(length), count, "{length} bytes");
        assert_eq!(read_cell(7, length, count), None, "{length} bytes");
        assert_eq!(read_cell(7, length, u64::MAX), None, "{length} bytes");
        assert_eq!(write_cell(1, length, count + 1), None, "{length} bytes");
        if count != 0 {
            let rest = (length - (count - 1) * PAYLOAD) as u32;
            let start = (count - 1) * PAYLOAD;
            assert_eq!(read_cell(7, length, count - 1), Some((7 + start, rest)));
            assert_eq!(write_cell(1, length, count), Some((start, rest)));
        }
    }
    assert_eq!(read_cell(7, PAYLOAD + 1, 0), Some((7, full)));
    assert_eq!(read_cell(7, PAYLOAD + 1, 1), Some((7 + PAYLOAD, 1)));
    assert_eq!(read_cell(u64::MAX, PAYLOAD + 1, 1), None);
}

/// A write's cell 0 is its table, 16 bytes a range and at most one cell, and
/// its data follows from cell 1 at its offset in the data.
#[test]
fn a_write_sends_its_table_then_its_data() {
    let full = FULL as u32;
    assert_eq!(write_cell(3, PAYLOAD + 1, 0), Some((0, 48)));
    assert_eq!(write_cell(3, PAYLOAD + 1, 1), Some((0, full)));
    assert_eq!(write_cell(3, PAYLOAD + 1, 2), Some((PAYLOAD, 1)));
    assert_eq!(write_cell(3, PAYLOAD + 1, 3), None);
    assert_eq!(write_cell(3, PAYLOAD + 1, u64::MAX), None);
    let most = TLShareMaximumWriteExtents as usize;
    assert_eq!(write_cell(most, 1, 0), Some((0, full)));
    assert_eq!(write_cell(most + 1, 1, 0), None);
    assert_eq!(write_cell(0, 1, 0), None);
    assert_eq!(write_cell(usize::MAX, 1, 0), None);
}

/// A batch's entries travel in order, each from a new cell, and the
/// sequence counts across them all.
#[test]
fn a_batch_counts_its_cells_across_its_entries() {
    let full = FULL as u32;
    let entry = |offset, length| ReadBatchEntry {
        handle: 5,
        offset,
        length,
    };
    let entries = [
        entry(100 * MIB, 1),
        entry(0, full),
        entry(50 * MIB, full + 1),
        entry(7 * MIB, MIB as u32),
        entry(9, 16 * 1024),
    ];
    assert_eq!(batch_cell(&entries, 0), Some((0, 100 * MIB, 1)));
    assert_eq!(batch_cell(&entries, 1), Some((1, 0, full)));
    assert_eq!(batch_cell(&entries, 2), Some((2, 50 * MIB, full)));
    assert_eq!(batch_cell(&entries, 3), Some((2, 50 * MIB + PAYLOAD, 1)));
    for cell in 0..16 {
        assert_eq!(
            batch_cell(&entries, 4 + cell),
            Some((3, 7 * MIB + cell * PAYLOAD, full))
        );
    }
    assert_eq!(batch_cell(&entries, 20), Some((4, 9, 16 * 1024)));
    assert_eq!(batch_cell(&entries, 21), None);
    assert_eq!(batch_cell(&entries, u64::MAX), None);
    assert_eq!(batch_cell(&entries[..1], 1), None);
    assert_eq!(batch_cell(&[], 0), None);
    // Twelve pages are twelve cells.
    let pages = batch_request(BATCH);
    for (index, page) in pages.entries().iter().enumerate() {
        assert_eq!(
            batch_cell(pages.entries(), index as u64),
            Some((index, page.offset, page.length))
        );
    }
    assert_eq!(batch_cell(pages.entries(), BATCH as u64), None);
}
