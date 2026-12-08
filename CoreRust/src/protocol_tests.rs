//! Codec checks over byte slices: the route proof, the doorbell request, a
//! route's GID and a write's table.
use crate::protocol;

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
    assert_eq!(protocol::TLRangeWindowMessages, 24);
    // Eight batches per acknowledgement (24 MiB read window); 771 frames in the receive ring.
    assert_eq!(protocol::TLRangeWindowMessages / protocol::TLRangeDepth, 8);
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

/// A write's table of ranges, the part of it a span of the data fills, and
/// the file end the data's first bytes reach.
#[test]
fn write_tables_parts_and_reach() {
    let range = |offset, length| protocol::WriteExtent { offset, length };
    // A table round-trips, and holds exactly the request's ranges and bytes.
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
