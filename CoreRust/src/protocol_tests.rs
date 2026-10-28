//! Frame codec checks over byte slices: each frame kind's fields, checksums
//! and reserved bytes.
use crate::{crc::checksum as crc, protocol};

#[test]
fn route_proof_rejects_each_changed_byte_and_nonzero_padding() {
    let mut expected = [0u8; 80];
    expected[0..4].copy_from_slice(&(protocol::TLShareRDMAProofMagic as u32).to_be_bytes());
    expected[4..8].copy_from_slice(&(protocol::TLShareRDMAProofVersion as u32).to_be_bytes());
    expected[8..12].copy_from_slice(&(protocol::TLShareRDMAProofClient as u32).to_be_bytes());
    expected[16] = 1;
    expected[48] = 2;
    expected[64] = 3;
    let check = |bytes: &[u8], nonce| {
        protocol::rdma_proof(
            bytes,
            protocol::TLShareRDMAProofClient as u32,
            nonce,
            &expected[48..64],
            &expected[64..80],
        )
    };
    assert!(check(&expected, Some(&expected[16..48])));
    for i in 0..80 {
        let mut bad = expected;
        bad[i] ^= 0x80;
        assert!(!check(&bad, Some(&expected[16..48])), "byte {i}");
        assert!(!check(&expected[..i], None));
    }
    let mut bad = expected;
    bad[16..48].fill(0);
    assert!(!check(&bad, None));
    let mut frame = vec![0u8; protocol::TLShareFrameBytes as usize];
    frame[..80].copy_from_slice(&expected);
    assert!(protocol::proof_padding(&frame));
    assert!(!protocol::proof_padding(&frame[..frame.len() - 1]));
    for i in 80..frame.len() {
        frame[i] = 1;
        assert!(!protocol::proof_padding(&frame));
        frame[i] = 0;
    }
}
#[test]
fn range_wire_bounds_keep_their_values() {
    assert_eq!(protocol::TLRangeSlotBytes, 1_052_672);
    assert_eq!(protocol::TLRangePayloadBytes, 1_048_576);
    assert_eq!(protocol::TLRangeWindowMessages, 12);
    // Four batches per acknowledgement; 771 frames in the receive ring.
    assert_eq!(protocol::TLRangeWindowMessages / protocol::TLRangeDepth, 4);
    assert_eq!(
        protocol::TLRangeSlotBytes / protocol::TLRangeFrameBytes * protocol::TLRangeDepth,
        771
    );
}
#[test]
fn doorbell_requests_need_zero_fields() {
    let mut doorbell = [0u8; 72];
    doorbell[..4].copy_from_slice(&(protocol::TLShareRequestMagic as u32).to_be_bytes());
    doorbell[4..8].copy_from_slice(&(protocol::TLShareProtocolVersion as u32).to_be_bytes());
    doorbell[8..12].copy_from_slice(&(protocol::TLShareOperationDoorbell).to_be_bytes());
    doorbell[16..24].copy_from_slice(&9u64.to_be_bytes());
    for auxiliary in [false, true] {
        let q = protocol::request(&doorbell, auxiliary).unwrap();
        assert_eq!(
            (q.operation as u64, q.request_id),
            (protocol::TLShareOperationDoorbell as u64, 9)
        );
        // Every field but magic, version, operation and request ID is zero.
        for byte in (12..16).chain(24..72) {
            let mut bad = doorbell;
            bad[byte] = 1;
            assert!(protocol::request(&bad, auxiliary).is_none(), "byte {byte}");
        }
        let mut bad = doorbell;
        bad[16..24].fill(0);
        assert!(protocol::request(&bad, auxiliary).is_none());
    }
}

const FRAME: usize = protocol::TLShareControlFrameBytes as usize;
const P: u64 = protocol::TLSharePayloadBytes as u64;
fn entry(index: u64) -> protocol::ReadBatchEntry {
    protocol::ReadBatchEntry {
        handle: 0x0101 + index,
        offset: 0x0303 * index,
        length: [1, 4096, P as u32][index as usize % 3],
    }
}
/// One valid frame of each kind, with multi-bit nonzero values.
fn uplinks() -> Vec<protocol::Uplink> {
    let mut entries = [protocol::ReadBatchEntry::default(); 12];
    for (index, e) in entries.iter_mut().enumerate() {
        *e = entry(index as u64);
    }
    let base = protocol::Uplink {
        sequence: 0x0505,
        ..Default::default()
    };
    vec![
        protocol::Uplink {
            kind: protocol::TLShareUplinkBatch,
            request: 0x0707,
            count: 12,
            entries,
            ..base
        },
        protocol::Uplink {
            kind: protocol::TLShareUplinkRead,
            request: 0x0707,
            handle: 0x0909,
            offset: 0x0b0b,
            length: 0x0d0d,
            ..base
        },
        protocol::Uplink {
            kind: protocol::TLShareUplinkWrite,
            request: 0x0707,
            handle: 0x0909,
            count: 0x0303,
            length: 0x0d0d,
            ..base
        },
        protocol::Uplink {
            kind: protocol::TLShareUplinkReadAck,
            ack_request: 0x0f0f,
            ack_next: 0x1111,
            ack_status: libc::EBADMSG as u32,
            ..base
        },
        // A successor: a BATCH that names the batch it follows.
        protocol::Uplink {
            kind: protocol::TLShareUplinkBatch,
            ack_request: 0x0f0f,
            request: 0x1313,
            count: 3,
            entries: {
                let mut three = [protocol::ReadBatchEntry::default(); 12];
                three[..3].copy_from_slice(&entries[..3]);
                three
            },
            ..base
        },
    ]
}
fn sealed(u: &protocol::Uplink) -> [u8; FRAME] {
    let mut frame = [0; FRAME];
    protocol::encode_uplink(u, &mut frame, crc);
    frame
}
fn reseal(frame: &mut [u8; FRAME]) {
    let checksum = crc(&frame[..372]);
    frame[372..376].copy_from_slice(&checksum.to_be_bytes());
}
#[test]
fn uplink_frames_reject_each_changed_byte_padding_and_kind_fields() {
    for u in uplinks() {
        let frame = sealed(&u);
        assert_eq!(protocol::uplink(&frame, crc), Some(u));
        assert!(protocol::uplink(&frame[..FRAME - 1], crc).is_none());
        assert!(protocol::uplink(&[&frame[..], &[0]].concat(), crc).is_none());
        // CRC32 covers the record and padding must stay zero: any single
        // changed byte is rejected unless the checksum is recomputed.
        for byte in 0..FRAME {
            let mut bad = frame;
            bad[byte] ^= 0x80;
            assert!(
                protocol::uplink(&bad, crc).is_none(),
                "kind {} byte {byte}",
                u.kind
            );
        }
        // With the checksum recomputed, each zero field of this kind, both
        // reserved words, magic, version and the kind itself are rules.
        let batch = u.kind as u64 == protocol::TLShareUplinkBatch as u64;
        let write = u.kind as u64 == protocol::TLShareUplinkWrite as u64;
        let range = u.handle != 0;
        let ack = u.ack_request != 0;
        let mut zero: Vec<std::ops::Range<usize>> = vec![0..8, 44..48, 368..372];
        if batch {
            zero.push(80 + 24 * u.count..368);
        } else {
            zero.push(80..368);
        }
        if !batch && !write {
            zero.push(12..16);
        }
        if write {
            // A WRITE's ranges are in its table: its offset field is zero.
            zero.push(64..72);
        }
        if batch {
            // A BATCH may name the batch it follows; it acknowledges nothing.
            zero.push(32..44);
        } else if !ack {
            zero.push(24..44);
        }
        if u.kind as u64 == protocol::TLShareUplinkReadAck as u64 {
            zero.push(48..56);
        }
        if !range {
            zero.push(56..80);
        }
        for field in zero {
            for byte in field {
                let mut bad = frame;
                bad[byte] ^= 0x40;
                reseal(&mut bad);
                assert!(
                    protocol::uplink(&bad, crc).is_none(),
                    "kind {} byte {byte}",
                    u.kind
                );
            }
        }
        // Kind 5 is not an uplink kind.
        for kind in [0, 5, 6, u32::MAX] {
            let mut bad = frame;
            bad[8..12].copy_from_slice(&kind.to_be_bytes());
            reseal(&mut bad);
            assert!(protocol::uplink(&bad, crc).is_none());
        }
        // The sequence is checked by the server against its own count.
        let mut other = u;
        other.sequence = 0;
        assert_eq!(protocol::uplink(&sealed(&other), crc), Some(other));
        let reject = |change: &dyn Fn(&mut protocol::Uplink)| {
            let mut bad = u;
            change(&mut bad);
            assert!(
                protocol::uplink(&sealed(&bad), crc).is_none(),
                "kind {}",
                u.kind
            );
        };
        if u.request != 0 {
            reject(&|b| b.request = 0);
        }
        if ack && !batch {
            reject(&|b| b.ack_request = 0);
            reject(&|b| b.ack_status = libc::EIO as u32);
        }
        if batch {
            reject(&|b| b.ack_next = 1);
            reject(&|b| b.ack_status = libc::EBADMSG as u32);
        }
        if batch {
            reject(&|b| b.count = 0);
            reject(&|b| b.count = 13);
        }
        if write {
            reject(&|b| b.count = 0);
            reject(&|b| b.count = protocol::TLShareMaximumWriteExtents as usize + 1);
            reject(&|b| b.handle = 0);
            reject(&|b| b.length = 0);
            reject(&|b| b.length = protocol::TLShareMaximumWriteBytes as u64 + 1);
            let mut edge = u;
            edge.count = protocol::TLShareMaximumWriteExtents as usize;
            edge.length = protocol::TLShareMaximumWriteBytes as u64;
            assert_eq!(protocol::uplink(&sealed(&edge), crc), Some(edge));
        } else if range {
            let maximum = protocol::TLShareMaximumReadBytes as u64;
            reject(&|b| b.handle = 0);
            reject(&|b| b.length = 0);
            reject(&|b| b.length = maximum + 1);
            reject(&|b| b.offset = i64::MAX as u64 - b.length + 1);
            let mut edge = u;
            edge.length = maximum;
            edge.offset = i64::MAX as u64 - maximum;
            assert_eq!(protocol::uplink(&sealed(&edge), crc), Some(edge));
        }
    }
    // Only a READ_ACK may carry EBADMSG; its successful form is status 0.
    let mut ack = uplinks()[3];
    ack.ack_status = 0;
    assert_eq!(protocol::uplink(&sealed(&ack), crc), Some(ack));
    let mut successor = uplinks()[4];
    successor.ack_status = libc::EBADMSG as u32;
    assert!(protocol::uplink(&sealed(&successor), crc).is_none());
    // A BATCH's follows field takes any request ID, and 0 at an idle lane.
    for follows in [0, 1, u64::MAX] {
        let mut batch = uplinks()[4];
        batch.ack_request = follows;
        assert_eq!(protocol::uplink(&sealed(&batch), crc), Some(batch));
    }
}

#[test]
fn uplink_batch_entries_follow_read_batch_syntax() {
    // A BATCH to an idle lane and one that follows another.
    for u in uplinks()
        .into_iter()
        .filter(|u| u.kind as u64 == protocol::TLShareUplinkBatch as u64)
    {
        let frame = sealed(&u);
        let parsed = protocol::uplink(&frame, crc).unwrap();
        assert_eq!(parsed.entries(), &u.entries[..u.count]);
        let last = 80 + 24 * (u.count - 1);
        for (at, value) in [
            (0, 0_u64.to_be_bytes().to_vec()),
            (8, (i64::MAX as u64).to_be_bytes().to_vec()),
            (16, 0_u32.to_be_bytes().to_vec()),
            (16, (P as u32 + 1).to_be_bytes().to_vec()),
            (20, 1_u32.to_be_bytes().to_vec()),
        ] {
            let mut bad = frame;
            bad[last + at..last + at + value.len()].copy_from_slice(&value);
            reseal(&mut bad);
            assert!(protocol::uplink(&bad, crc).is_none(), "entry field {at}");
        }
        // A full payload at the largest signed offset is still valid.
        let mut edge = u;
        edge.entries[u.count - 1] = protocol::ReadBatchEntry {
            handle: 1,
            offset: i64::MAX as u64 - P,
            length: P as u32,
        };
        assert_eq!(protocol::uplink(&sealed(&edge), crc), Some(edge));
    }
}

#[test]
fn refusal_codec_round_trips_and_rejects_changes() {
    let mut header = [0xa5u8; 64];
    protocol::encode_refusal(&mut header, 71, 2, 1 << 40, 4096, libc::EBADF as u32, crc);
    assert_eq!(
        &header[..4],
        &(protocol::TLShareRefusalMagic as u32).to_be_bytes()
    );
    assert_eq!(&header[32..36], &4096u32.to_be_bytes());
    assert_eq!(
        protocol::refusal(&header, 71, 2, 1 << 40, 4096, crc),
        Some(libc::EBADF)
    );
    assert!(protocol::refusal(&header[..63], 71, 2, 1 << 40, 4096, crc).is_none());
    for byte in 0..64 {
        let mut bad = header;
        bad[byte] ^= 0x80;
        assert!(
            protocol::refusal(&bad, 71, 2, 1 << 40, 4096, crc).is_none(),
            "byte {byte}"
        );
    }
    // Reserved bytes stay zero, even under a matching checksum.
    for byte in 40..60 {
        let mut bad = header;
        bad[byte] = 1;
        let checksum = crc(&bad[..60]);
        bad[60..].copy_from_slice(&checksum.to_be_bytes());
        assert!(
            protocol::refusal(&bad, 71, 2, 1 << 40, 4096, crc).is_none(),
            "byte {byte}"
        );
    }
    // The frame must be the one this receive expects.
    for (id, sequence, offset, length) in [
        (72, 2, 1 << 40, 4096),
        (71, 1, 1 << 40, 4096),
        (71, 2, 1, 4096),
        (71, 2, 1 << 40, 4097),
    ] {
        assert!(protocol::refusal(&header, id, sequence, offset, length, crc).is_none());
    }
    // A refusal always carries an errno.
    for status in [0, u32::MAX] {
        protocol::encode_refusal(&mut header, 71, 2, 1 << 40, 4096, status, crc);
        assert!(protocol::refusal(&header, 71, 2, 1 << 40, 4096, crc).is_none());
    }
    // A data header is never a refusal.
    header[..4].copy_from_slice(&(protocol::TLShareDataMagic as u32).to_be_bytes());
    assert!(protocol::refusal(&header, 71, 2, 1 << 40, 4096, crc).is_none());
}

/// A FINAL's response record: the fields a final Write response carries.
fn final_response(id: u64, status: u32, handle: u64, transferred: u64) -> [u8; 128] {
    let mut r = [0; 128];
    r[0..4].copy_from_slice(&(protocol::TLShareResponseMagic as u32).to_be_bytes());
    r[4..8].copy_from_slice(&(protocol::TLShareProtocolVersion as u32).to_be_bytes());
    r[8..12].copy_from_slice(&status.to_be_bytes());
    r[16..24].copy_from_slice(&id.to_be_bytes());
    r[24..32].copy_from_slice(&handle.to_be_bytes());
    r[32..40].copy_from_slice(&0x1313_u64.to_be_bytes());
    r[40..48].copy_from_slice(&transferred.to_be_bytes());
    r[48..56].copy_from_slice(&0x1515_u64.to_be_bytes());
    r
}
fn sealed_downlink(d: &protocol::Downlink) -> [u8; FRAME] {
    let mut frame = [0; FRAME];
    protocol::encode_downlink(d, &mut frame, crc);
    frame
}
fn reseal_downlink(frame: &mut [u8; FRAME]) {
    let checksum = crc(&frame[..172]);
    frame[172..176].copy_from_slice(&checksum.to_be_bytes());
}
#[test]
fn downlink_codec_round_trips_and_rejects_changes() {
    const ID: u64 = 0x0707;
    let frames = [
        protocol::Downlink::window(ID, 0x1111, 0),
        protocol::Downlink::window(ID, 0x1111, libc::EBADMSG as u32),
        protocol::Downlink::last(ID, false, final_response(ID, 0, 0x0909, 0x0b0b)),
        protocol::Downlink::last(
            ID,
            false,
            final_response(ID, libc::ENOSPC as u32, 0x0909, 0x0b),
        ),
        protocol::Downlink::last(ID, true, final_response(ID, libc::EROFS as u32, 0, 0)),
    ];
    for d in frames {
        let frame = sealed_downlink(&d);
        assert_eq!(protocol::downlink(&frame, ID, crc), Some(d));
        assert!(protocol::downlink(&frame, ID + 1, crc).is_none());
        assert!(protocol::downlink(&frame[..FRAME - 1], ID, crc).is_none());
        for byte in 0..FRAME {
            let mut bad = frame;
            bad[byte] ^= 0x80;
            assert!(
                protocol::downlink(&bad, ID, crc).is_none(),
                "kind {} byte {byte}",
                d.kind
            );
        }
        // With the checksum recomputed: magic, version, both reserved words,
        // the flags word and, in an acknowledgement, the whole response.
        let mut rules: Vec<usize> = (0..8).chain(12..16).chain(36..40).chain(168..172).collect();
        if d.kind as u64 == protocol::TLShareDownlinkWindowAck as u64 {
            rules.extend(40..168);
        } else {
            // A FINAL's next, and its response's identity and status.
            rules.extend((24..32).chain(40..48).chain(48..52).chain(56..64));
        }
        for byte in rules {
            let mut bad = frame;
            bad[byte] ^= 0x40;
            reseal_downlink(&mut bad);
            assert!(
                protocol::downlink(&bad, ID, crc).is_none(),
                "kind {} byte {byte}",
                d.kind
            );
        }
        for kind in [0, 3, u32::MAX] {
            let mut bad = d;
            bad.kind = kind;
            assert!(protocol::downlink(&sealed_downlink(&bad), ID, crc).is_none());
        }
    }
    // An acknowledgement carries 0 or EBADMSG, nothing else.
    let ack = protocol::Downlink::window(ID, 3, libc::EIO as u32);
    assert!(protocol::downlink(&sealed_downlink(&ack), ID, crc).is_none());
    // The header status is the response's; a refusal carries an errno and
    // no handle or transferred bytes.
    let mut mismatch = frames[3];
    mismatch.status = libc::EIO as u32;
    assert!(protocol::downlink(&sealed_downlink(&mismatch), ID, crc).is_none());
    for response in [
        final_response(ID, 0, 0, 0),
        final_response(ID, libc::EROFS as u32, 1, 0),
        final_response(ID, libc::EROFS as u32, 0, 1),
    ] {
        let refused = protocol::Downlink::last(ID, true, response);
        assert!(protocol::downlink(&sealed_downlink(&refused), ID, crc).is_none());
    }
    let foreign = protocol::Downlink::last(ID, false, final_response(ID + 1, 0, 9, 9));
    assert!(protocol::downlink(&sealed_downlink(&foreign), ID, crc).is_none());
}

/// A route GID is sixteen bytes, nonzero and not multicast.
#[test]
fn gid_valid_refuses_zero_multicast_and_other_lengths() {
    assert!(!protocol::gid_valid(&[0; 16]));
    let mut multicast = [0; 16];
    multicast[0] = 0xff;
    assert!(!protocol::gid_valid(&multicast));
    multicast[1..].fill(1);
    assert!(!protocol::gid_valid(&multicast));
    let mut link_local = [0; 16];
    link_local[..2].copy_from_slice(&[0xfe, 0x80]);
    link_local[15] = 1;
    assert!(protocol::gid_valid(&link_local));
    let mut last = [0; 16];
    last[15] = 1;
    assert!(protocol::gid_valid(&last));
    assert!(!protocol::gid_valid(&last[1..]));
    assert!(!protocol::gid_valid(&[1; 17]));
    assert!(!protocol::gid_valid(&[]));
}

/// A write's messages: the table of its ranges, then its data a payload at
/// a time; the header of each names its data offset.
#[test]
fn write_geometry_tables_parts_and_reach() {
    let range = |offset, length| protocol::WriteExtent { offset, length };
    assert_eq!(
        [1, P, P + 1, 3 * P].map(protocol::write_messages),
        [2, 2, 3, 4]
    );
    assert_eq!(protocol::write_payload(0, 7, 3 * P), 7 * 16);
    assert_eq!(
        (1..=4)
            .map(|s| protocol::write_payload(s, 1, 2 * P + 5))
            .collect::<Vec<_>>(),
        [P as usize, P as usize, 5, 0]
    );
    assert_eq!(
        [0, 1, 2, 3].map(protocol::write_data_offset),
        [0, 0, P, 2 * P]
    );
    // A table round-trips, and holds exactly the frame's ranges and bytes.
    let ranges = [
        range(9 << 30, 4096),
        range(0, 1),
        range(i64::MAX as u64 - 7, 7),
    ];
    let mut table = [0xa5; 48];
    protocol::encode_write_extents(&ranges, &mut table);
    assert_eq!(&table[..8], &(9_u64 << 30).to_be_bytes());
    assert_eq!(&table[24..32], &1_u64.to_be_bytes());
    assert_eq!(
        protocol::write_extents(&table, 3, 4104),
        Some(ranges.to_vec())
    );
    for (bytes, count, length) in [
        (&table[..32], 3, 4104),
        (&table[..], 2, 4104),
        (&table[..], 3, 4103),
    ] {
        assert_eq!(protocol::write_extents(bytes, count, length), None);
    }
    assert!(protocol::write_extents_valid(&ranges, 4104));
    for bad in [
        vec![],
        vec![range(0, 0), range(0, 4104)],
        vec![range(i64::MAX as u64 - 6, 4104)],
        vec![range(0, u64::MAX), range(0, 4105)],
        vec![range(0, 1); protocol::TLShareMaximumWriteExtents as usize + 1],
        // Overlapping ranges, in either order.
        vec![range(100, 10), range(105, 4094)],
        vec![range(105, 4094), range(100, 10)],
    ] {
        let length = bad.iter().fold(0_u64, |sum, r| sum.wrapping_add(r.length));
        assert!(
            !protocol::write_extents_valid(&bad, length),
            "{:?}",
            &bad[..bad.len().min(2)]
        );
    }
    let most: Vec<_> = (0..protocol::TLShareMaximumWriteExtents as u64)
        .map(|i| range(i * 2, 1))
        .collect();
    assert!(protocol::write_extents_valid(&most, most.len() as u64));
    // Ranges that only touch do not overlap.
    assert!(protocol::write_extents_valid(
        &[range(10, 5), range(0, 10), range(15, 1)],
        16
    ));
    // A span of the data names the ranges, or parts of them, it fills.
    let ranges = [range(1000, 10), range(0, 20), range(500, 5)];
    assert_eq!(
        protocol::write_extents_part(&ranges, 0, 35),
        ranges.to_vec()
    );
    assert_eq!(
        protocol::write_extents_part(&ranges, 5, 20),
        [range(1005, 5), range(0, 15)]
    );
    assert_eq!(
        protocol::write_extents_part(&ranges, 30, 5),
        [range(500, 5)]
    );
    assert!(protocol::write_extents_part(&ranges, 35, 5).is_empty());
    // The first bytes of the data reach the furthest end they filled.
    assert_eq!(
        [0, 3, 10, 25, 30, 35].map(|n| protocol::write_extents_reach(&ranges, n)),
        [0, 1003, 1010, 1010, 1010, 1010]
    );
    assert_eq!(
        protocol::write_extents_reach(&[range(0, 20), range(5, 3)], 21),
        20
    );
}
