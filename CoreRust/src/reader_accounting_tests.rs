use super::*;
use crate::protocol;
fn response(size: u64, allocated: u64, prefix: u64, attributes: bool) -> Response {
    let mut bytes = [0u8; size_of::<protocol::TLShareResponseWire>()];
    if attributes {
        bytes[12..16].copy_from_slice(&(protocol::TLShareItemTypeFile as u32).to_be_bytes());
    }
    for (offset, value) in [(40, prefix), (48, size), (56, allocated)] {
        bytes[offset..offset + 8].copy_from_slice(&value.to_be_bytes());
    }
    Response(bytes)
}
#[test]
fn bounds_allocation_and_lifetime_counters_survive_reset() {
    let reader = Accounting::default();
    let lane = Accounting::default();
    // SAFETY: these ledgers are exclusively owned by this test thread, and no
    // operation calls foreign code, starts workers or allows callback reentry.
    unsafe {
        assert_eq!((reader.next(), reader.next()), (1, 2));
        reader.set_size(7, 100);
        assert_eq!(reader.charge(7, &response(100, 0, 0, false), 9), 9);
        assert!(!reader.get(7).has_allocation);
        reader.remember(7, 100, 4096);
        // The first 13 bytes fill the first range and 8 of the second, which
        // ends furthest.
        let extents = [
            protocol::WriteExtent {
                offset: 90,
                length: 5,
            },
            protocol::WriteExtent {
                offset: 105,
                length: 20,
            },
        ];
        let partial = reader.partial(7, &extents, &response(100, 0, 13, false), 4096, false);
        assert_eq!(
            (partial.prefix, partial.charge, partial.attributes),
            (13, 4096, false)
        );
        let known = reader.get(7);
        assert_eq!((known.size, known.allocated), (113, 8192));
        assert_eq!(reader.charge(7, &response(113, 8192, 13, false), 999), 0);
        let partial = reader.partial(7, &[], &response(110, 4096, 0, true), 999, false);
        assert_eq!(
            (partial.prefix, partial.charge, partial.attributes),
            (0, 0, true)
        );
        assert_eq!((reader.get(7).size, reader.get(7).allocated), (110, 8192));
        reader.release(8192, 4096);
        reader.release(4096, 8192);
        lane.remember(7, 0, 33);
        reader.copy_size(&lane, 7);
        assert_eq!((lane.get(7).size, lane.get(7).allocated), (110, 33));
        reader.copy_size(&reader, 7);
        assert_eq!(reader.get(7).allocated, 8192);
        let counters = reader.sample();
        assert_eq!((counters.committed, counters.released), (4105, 4096));
        reader.reset();
        assert!(!reader.get(7).has_size && !reader.get(7).has_allocation);
        assert_eq!(reader.next(), 1);
        let counters = reader.sample();
        assert_eq!((counters.committed, counters.released), (4105, 4096));
        lane.forget(7);
        assert!(!lane.get(7).has_size);
    }
}
#[test]
fn parallel_partial_and_reconciliation_charge_once() {
    let reader = Accounting::default();
    // SAFETY: unique test-thread ownership; lane completion is represented by
    // sequential updates, and reconciliation occurs only after they finish.
    unsafe {
        reader.remember(9, 100, 4096);
        let before = reader.get(9);
        let partial = reader.partial(9, &[], &response(200, 8192, 13, true), 12288, true);
        assert_eq!(
            (partial.prefix, partial.charge, partial.attributes),
            (13, 0, false)
        );
        assert_eq!(
            (
                reader.get(9).size,
                reader.get(9).allocated,
                reader.committed()
            ),
            (100, 4096, 0)
        );
        reader.remember(9, 200, 8192);
        assert_eq!(
            reader.reconcile(9, before, &response(200, 8192, 0, true), 12288),
            4096
        );
        assert_eq!(reader.committed(), 4096);
        let before = reader.get(9);
        assert_eq!(
            reader.reconcile(9, before, &response(250, 0, 0, true), 12288),
            12288
        );
        assert_eq!(reader.committed(), 16384);
        assert_eq!((reader.get(9).size, reader.get(9).allocated), (250, 8192));
        let partial = reader.partial(9, &[], &response(0, 0, 0, false), 999, false);
        assert_eq!((partial.charge, partial.prefix), (0, 0));
        assert_eq!(reader.get(9).size, 250);
    }
}
