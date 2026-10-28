//! Cache invariants and byte-copy bounds through the internal implementation.
use super::*;
use crate::protocol;
use proptest::prelude::*;
fn invariant(c: &Cache) {
    let mut ready = 0;
    let mut current = 0;
    let mut owned = 0;
    for bank in 0..BANKS {
        assert!(c.states[bank] <= RotorFSCacheCurrent as u8);
        ready += u32::from(c.states[bank] == RotorFSCacheReady as u8);
        current += u32::from(c.states[bank] == RotorFSCacheCurrent as u8);
        if c.owned[bank] {
            owned += 1;
            if c.stream_count != 0 {
                assert!(c.stream_banks[..c.stream_count as usize].contains(&(bank as u32)));
            }
        }
    }
    assert_eq!((ready, current), (c.ready, u32::from(c.current_ready)));
    if c.current_ready {
        assert_eq!(c.states[c.current as usize], RotorFSCacheCurrent as u8);
    }
    assert!(c.stream_cursor <= c.stream_count && c.stream_count <= RANGE_BANKS as u32);
    if c.stream_count != 0 {
        assert_eq!(owned, c.stream_count);
    } else {
        assert!(owned <= 2 * TLShareReadBatchMaximum as u32);
    }
    let held_ready = (0..BANKS)
        .filter(|&bank| c.owned[bank] && c.states[bank] as u64 == RotorFSCacheReady)
        .count() as u32;
    assert_eq!(
        c.in_flight,
        if c.stream_count == 0 {
            owned != held_ready
        } else {
            owned != 0
        }
    );
    for i in 0..c.stream_count as usize {
        assert!(!c.stream_banks[..i].contains(&c.stream_banks[i]));
    }
}
fn reserve(c: &mut Cache, n: u32) -> Vec<u32> {
    let mut banks = vec![0; n as usize];
    // SAFETY: exclusive cache and disjoint output sized to n bank indices.
    assert!(unsafe { reserve_banks(c, banks.as_mut_ptr(), n) });
    banks
}
fn rearm(c: &mut Cache, banks: &[u32]) -> bool {
    // SAFETY: exclusive cache; immutable bounded bank list remains live through return.
    unsafe { rearm_banks(c, banks.as_ptr(), banks.len() as u32) }
}
fn fill(c: &mut Cache, offset: u64) {
    let range = c.begin(
        1 << 30,
        offset,
        RANGE_BYTES,
        RotorFSCacheExplicitDemand as u32,
    );
    assert_eq!((range.offset, range.length), (offset, RANGE_BYTES));
    let banks = reserve(c, RANGE_BANKS as u32);
    for (i, bank) in banks.iter().enumerate() {
        assert!(c.publish(
            *bank as usize,
            offset + i as u64 * BANK_BYTES,
            BANK_BYTES as u32,
            false
        ));
    }
    c.complete();
    invariant(c);
}
#[test]
fn file_switch_keeps_banks_and_late_publication_uses_the_admitted_handle() {
    let c = &mut Cache::default();
    c.select(10, 0, 0);
    let first = c.begin(1 << 30, 0, 1024, RotorFSCacheDemand as u32);
    assert_eq!(first.handle, 10);
    let banks = reserve(c, 1);
    c.select(20, 0, 0);
    assert_eq!(
        c.begin(1 << 30, 0, 1024, RotorFSCacheDemand as u32).length,
        0
    );
    assert!(c.publish(banks[0] as usize, 0, 1024, false));
    c.complete();
    assert!(!c.contains(0));
    c.select(10, 0, 0);
    assert_eq!(c.prepare(0, true).0, RotorFSCacheHit as u32);
    let first_bank = c.current;
    c.select(20, 0, 0);
    assert_eq!(
        c.begin(1 << 30, 0, 1024, RotorFSCacheDemand as u32).handle,
        20
    );
    let banks = reserve(c, 1);
    assert_ne!(banks[0], first_bank);
    assert!(c.publish(banks[0] as usize, 0, 1024, false));
    c.complete();
    assert_eq!(c.prepare(0, true).0, RotorFSCacheHit as u32);
    assert_ne!(c.current, first_bank);
    c.select(10, 0, 0);
    assert_eq!(c.prepare(0, true).0, RotorFSCacheHit as u32);
    assert_eq!(c.current, first_bank);
    c.drain();
    c.reset();
    c.select(10, 0, 0);
    assert!(!c.contains(0));
    invariant(c);
}

#[test]
fn handle_retirement_preserves_another_files_pin_and_waits_for_matching_dma() {
    let c = &mut Cache::default();
    c.select(10, 0, RANGE_BYTES);
    fill(c, 0);
    c.select(20, 0, RANGE_BYTES);
    fill(c, 0);
    c.select(10, RANGE_BYTES, RANGE_BYTES);
    assert_eq!(
        c.begin(
            1 << 30,
            RANGE_BYTES,
            BANK_BYTES,
            RotorFSCacheExplicitPrefetch as u32
        )
        .handle,
        10
    );
    let owned = reserve(c, 1)[0] as usize;
    c.select(20, 0, RANGE_BYTES);
    let (_, view) = c.prepare(0, true);
    let view = view.unwrap();
    assert!(c.retire_handle(10));
    assert!(c.owned[owned]);
    assert_eq!(c.states[owned] as u64, RotorFSCacheReserved);
    assert_eq!(c.current, view.bank);
    assert!(c.current_ready && c.covers(0, RANGE_BYTES as usize));
    invariant(c);
    // The admitted producer can still publish after the first retirement pass.
    assert!(c.publish(owned, RANGE_BYTES, BANK_BYTES as u32, false));
    c.complete();
    assert!(!c.retire_handle(10));
    assert!(!c.handles.contains(&10));
    assert_eq!(c.current, view.bank);
    assert!(c.current_ready && c.covers(0, RANGE_BYTES as usize));
    invariant(c);
}

#[test]
fn handle_retirement_never_releases_unpublished_batch_banks_with_old_tags() {
    let c = &mut Cache::default();
    // Every bank holds data; handle 10's are the oldest.
    for handle in 10..(10 + BANKS / RANGE_BANKS) as u64 {
        c.select(handle, 0, 0);
        fill(c, 0);
    }
    let banks = c.reserve_batch(12).unwrap();
    assert!(banks.iter().any(|&bank| c.handles[bank as usize] == 10));
    assert!(!c.retire_handle(10));
    for &bank in &banks {
        assert!(c.owned[bank as usize]);
        assert_eq!(c.states[bank as usize] as u64, RotorFSCacheReserved);
    }
    let entries: Vec<_> = (0..12)
        .map(|index| crate::protocol::ReadBatchEntry {
            handle: 40,
            offset: index * 4096,
            length: 4096,
        })
        .collect();
    assert!(c.finish_batch(&entries, &banks));
    c.release_batch(&banks);
    c.select(40, 0, 0);
    assert!(c.covers(0, 12 * 4096));
    invariant(c);
}
#[test]
fn only_newly_consumed_speculative_bytes_receive_credit() {
    let c = &mut Cache::default();
    c.select(7, 0, 1024);
    assert_eq!(
        c.begin(4096, 0, 0, RotorFSCachePrefetch as u32).length,
        1024
    );
    let banks = reserve(c, 1);
    assert!(c.publish(banks[0] as usize, 0, 1024, false));
    c.complete();
    assert_eq!(c.prepare(0, true).0, RotorFSCacheHit as u32);
    // SAFETY: fixture owns the condition-equivalent exclusive cache and pin.
    unsafe {
        assert_eq!(consumed(c, 0, 512), 512);
        assert_eq!(consumed(c, 0, 512), 0);
        assert_eq!(consumed(c, 256, 512), 256);
        assert_eq!(consumed(c, 768, 256), 256);
    }
    assert_eq!(c.begin(4096, 0, 0, RotorFSCachePrefetch as u32).length, 0);
    c.select(8, 0, 0);
    assert_eq!(c.begin(4096, 0, 1, RotorFSCacheDemand as u32).length, 1);
    invariant(c);
}
#[test]
fn initial_prefetch_recycles_consumed_partial_banks_without_touching_the_pin() {
    let c = &mut Cache::default();
    for index in 0..BANKS {
        c.select(1, index as u64 * TLRangePayloadBytes as u64, 0);
        let r = c.begin(
            128 * TLRangePayloadBytes as u64,
            index as u64 * TLRangePayloadBytes as u64,
            TLRangePayloadBytes as u64,
            RotorFSCacheDemand as u32,
        );
        let banks = reserve(c, 1);
        assert!(c.publish(banks[0] as usize, r.offset, r.length as u32, false));
        c.complete();
        assert_eq!(c.prepare(r.offset, true).0, RotorFSCacheHit as u32);
        // SAFETY: copied demand range is pinned and exclusively owned by fixture.
        unsafe { read_progress(c, r.offset + r.length) };
    }
    let pin = c.current;
    c.select(
        1,
        BANKS as u64 * TLRangePayloadBytes as u64,
        TLRangePayloadBytes as u64,
    );
    let r = c.begin(
        128 * TLRangePayloadBytes as u64,
        0,
        0,
        RotorFSCachePrefetch as u32,
    );
    assert_eq!(r.length, TLRangePayloadBytes as u64);
    assert_ne!(reserve(c, 1)[0], pin);
    invariant(c);
}
#[test]
fn ownership_pins_retries_drain_and_retirement() {
    let c = &mut Cache::default();
    invariant(c);
    let ranges = (BANKS / RANGE_BANKS) as u64;
    for i in 0..ranges {
        fill(c, i * RANGE_BYTES);
    }
    assert_eq!(c.ready, BANKS as u32);
    let (status, view) = c.prepare(17, true);
    assert_eq!(status, RotorFSCacheHit as u32);
    let view = view.unwrap();
    assert_eq!(
        (view.offset, view.length, c.current_ready),
        (0, BANK_BYTES as u32, true)
    );
    let pinned = view.bank;
    c.ages[pinned as usize] = 0;
    let range = c.begin(
        1 << 30,
        ranges * RANGE_BYTES,
        RANGE_BYTES,
        RotorFSCacheExplicitDemand as u32,
    );
    assert_eq!(range.length, RANGE_BYTES);
    assert_eq!(c.states[pinned as usize], RotorFSCacheCurrent as u8);
    assert!(!c.stream_banks[..c.stream_count as usize].contains(&pinned));
    invariant(c);
    let banks = reserve(c, RANGE_BANKS as u32);
    let mut extra = 0;
    // SAFETY: available range is exhausted, and output is disjoint even on rejection.
    assert!(!unsafe { reserve_banks(c, &mut extra, 1) });
    c.release(&banks);
    assert!(!rearm(c, &[pinned]));
    assert!(rearm(c, &banks));
    assert!(c.publish(banks[0] as usize, range.offset, BANK_BYTES as u32, false));
    assert!(!rearm(c, &banks));
    invariant(c);
    c.drain();
    assert_eq!((c.ready, c.current_ready, c.in_flight), (0, false, true));
    assert!(c.publish(
        banks[1] as usize,
        range.offset + BANK_BYTES,
        BANK_BYTES as u32,
        false
    ));
    assert!(!c.contains(range.offset + BANK_BYTES));
    assert_eq!(c.begin(u64::MAX, 0, 1, RotorFSCacheDemand as u32).length, 0);
    c.complete();
    invariant(c);
    c.reset();
    invariant(c);
    assert!(!c.discard && c.ahead == 0);
    let range = c.begin(1 << 30, 0, 1, RotorFSCacheDemand as u32);
    assert_eq!(range.length, 1);
    let banks = reserve(c, 1);
    c.release(&banks);
    assert!(c.owned[banks[0] as usize]);
    assert_eq!(c.states[banks[0] as usize], RotorFSCacheFree as u8);
    assert_eq!(c.begin(1 << 30, 99, 1, RotorFSCacheDemand as u32).length, 0);
    assert!(!c.publish(banks[0] as usize, 0, 1, true));
    c.complete();
    invariant(c);
}
#[test]
fn frontier_saturation() {
    let c = &mut Cache::default();
    assert_eq!(c.prepare(0, false).0, RotorFSCacheUnavailable as u32);
    assert!(c.prepare(0, false).1.is_none());
    assert_eq!(c.begin(0, 0, 1, RotorFSCacheDemand as u32).length, 0);
    let r = c.begin(u64::MAX, u64::MAX - 1, u64::MAX, RotorFSCacheDemand as u32);
    assert_eq!(
        (r.offset, r.length, r.offset + r.length),
        (u64::MAX - 1, 1, u64::MAX)
    );
    c.complete();
    c.reset();
    fill(c, 0);
    // SAFETY: exclusive frontier update, no producer/copy accesses cache.
    unsafe {
        read_progress(c, 65536);
    }
    c.select(0, 65536, RANGE_BYTES);
    assert_eq!((c.ahead, c.high_water), (RANGE_BYTES, 65536));
    c.select(0, 65536, 4 * RANGE_BYTES);
    assert_eq!(c.ahead, 2 * RANGE_BYTES);
    c.select(0, 100 * RANGE_BYTES, 0);
    assert_eq!(c.ahead, 0);
    let r = c.begin(1 << 30, 100, 1, RotorFSCacheDemand as u32);
    assert_eq!((r.length, c.high_water), (1, 100));
    c.complete();
    c.reset();
    for i in 0..BANKS {
        let r = c.begin(
            1 << 30,
            i as u64 * 1024,
            1,
            RotorFSCacheExplicitDemand as u32,
        );
        let banks = reserve(c, 1);
        assert_eq!(r.length, 1);
        assert!(c.publish(banks[0] as usize, r.offset, 1, false));
        c.complete();
    }
    c.high_water = 0;
    assert_eq!(
        c.begin(
            1 << 30,
            RANGE_BYTES,
            RANGE_BYTES,
            RotorFSCacheExplicitPrefetch as u32
        )
        .length,
        0
    );
    assert_eq!(
        (c.ready, c.in_flight, c.high_water),
        (BANKS as u32, false, 0)
    );
    c.high_water = u64::MAX - 8;
    for i in 0..BANKS {
        c.offsets[i] = u64::MAX - i as u64 - 1;
    }
    assert_eq!(
        c.begin(
            u64::MAX,
            u64::MAX - 1,
            1,
            RotorFSCacheExplicitPrefetch as u32
        )
        .length,
        1
    );
    // The oldest fully consumed bank remains eligible even at saturated offsets.
    assert_eq!(reserve(c, 1), vec![8]);
    c.complete();
    invariant(c);
}
/// What a step does to a range in flight, on its stream bank `at`.
#[derive(Clone, Copy, Debug)]
enum Transition {
    Complete,
    Publish,
    /// Release the bank and reserve it again.
    Rearm,
    /// A copy pins the bank, by its offset.
    Hit,
    Unavailable,
}
/// One step of a reader: when nothing is in flight, a demand range of the
/// file `handle` at `offset`, for `desired` bytes; otherwise `transition` on
/// the stream bank `at` names, modulo the range's banks.
#[derive(Clone, Copy, Debug)]
struct Step {
    handle: u64,
    offset: u64,
    desired: u64,
    transition: Transition,
    at: u32,
}
fn step() -> impl Strategy<Value = Step> {
    let size = 1_u64 << 30;
    (
        0..8_u64,
        prop_oneof![
            0..size,
            (0..size / BANK_BYTES).prop_map(|bank| bank * BANK_BYTES),
        ],
        1..=RANGE_BYTES,
        prop_oneof![
            1 => Just(Transition::Complete),
            3 => Just(Transition::Publish),
            1 => Just(Transition::Rearm),
            2 => Just(Transition::Hit),
            1 => Just(Transition::Unavailable),
        ],
        any::<u32>(),
    )
        .prop_map(|(handle, offset, desired, transition, at)| Step {
            handle,
            offset,
            desired,
            transition,
            at,
        })
}
crate::property::properties! {
    cases = 128;
    /// Demand ranges of eight files, published, released and rearmed,
    /// pinned and completed in any order, keep every invariant after each
    /// step. Publication is the likeliest step, so walks fill the pool and
    /// later ranges recycle Ready banks around a pinned one.
    #[test]
    fn transitions_keep_the_cache_invariant(steps in prop::collection::vec(step(), 1..1000)) {
        let c = &mut Cache::default();
        let mut range = Range::default();
        for step in steps {
            if !c.in_flight {
                c.select(step.handle, step.offset, 0);
                range = c.begin(1 << 30, step.offset, step.desired, RotorFSCacheDemand as u32);
            } else {
                let at = step.at % c.stream_count;
                let bank = c.stream_banks[at as usize];
                match step.transition {
                    Transition::Complete => {
                        c.complete();
                    }
                    Transition::Publish => {
                        c.publish(
                            bank as usize,
                            range.offset + u64::from(at) * BANK_BYTES,
                            BANK_BYTES as u32,
                            false,
                        );
                    }
                    Transition::Rearm => {
                        c.release(&[bank]);
                        rearm(c, &[bank]);
                    }
                    Transition::Hit => {
                        c.prepare(c.offsets[bank as usize], true);
                    }
                    Transition::Unavailable => {
                        c.prepare(0, false);
                    }
                }
            }
            invariant(c);
        }
        c.complete();
        invariant(c);
    }
}
#[test]
fn copy_bounds_headers_and_output_canaries() {
    let slot = protocol::TLRangeSlotBytes as usize;
    let payload = TLRangePayloadBytes as usize;
    let header = size_of::<protocol::TLShareDataHeader>();
    let mut slab = vec![0; slot * TLRangeDepth as usize * 2];
    let view = CopyView {
        offset: 39,
        length: (2 * payload + 17) as u32,
        bank: 1,
    };
    for i in 0..3 {
        let start = (view.bank as usize * TLRangeDepth as usize + i) * slot;
        let n = if i == 2 { 17 } else { payload };
        slab[start + 32..start + 36].copy_from_slice(&(n as u32).to_be_bytes());
        for j in 0..n {
            slab[start + header + j] = (i * 31 + j) as u8;
        }
    }
    let length = payload + 23;
    let mut output = vec![0xa5; length + 16];
    let relative = payload - 7;
    // SAFETY: view pins initialized bank; output is a distinct allocation with length writable bytes.
    assert!(unsafe {
        copy_bytes(
            &view,
            slab.as_ptr(),
            slab.len(),
            slot as u32,
            view.offset + relative as u64,
            output.as_mut_ptr().add(8),
            length,
        )
    });
    for i in 0..length {
        assert_eq!(
            output[i + 8],
            (((relative + i) / payload) * 31 + (relative + i) % payload) as u8
        );
    }
    assert!(
        output[..8]
            .iter()
            .chain(&output[length + 8..])
            .all(|b| *b == 0xa5)
    );
    for (slot_bytes, offset, length, bytes) in [
        (0, 39, 1, slab.len()),
        (slot as u32, 38, 1, slab.len()),
        (slot as u32, 39, view.length as usize + 1, slab.len()),
        (slot as u32, 39, 1, 1),
    ] {
        // SAFETY: each invalid range must be rejected before accessing storage.
        assert!(!unsafe {
            copy_bytes(
                &view,
                slab.as_ptr(),
                bytes,
                slot_bytes,
                offset,
                output.as_mut_ptr(),
                length,
            )
        });
    }
    for view in [
        CopyView {
            offset: 8,
            length: 0,
            bank: 0,
        },
        CopyView {
            offset: u64::MAX,
            length: 2,
            bank: 0,
        },
        CopyView {
            offset: 0,
            length: 7,
            bank: 0,
        },
        CopyView {
            offset: 9,
            length: 8,
            bank: 0,
        },
    ] {
        let mut output = [0xa5; 32];
        // SAFETY: invalid geometry must reject before copying; both allocations
        // remain live and disjoint even for overflowing or zero-progress views.
        assert!(!unsafe {
            copy_bytes(
                &view,
                slab.as_ptr(),
                slab.len(),
                slot as u32,
                8,
                output.as_mut_ptr(),
                1,
            )
        });
        assert_eq!(output, [0xa5; 32]);
    }
    for invalid in [0_u32, u32::MAX] {
        let start = view.bank as usize * TLRangeDepth as usize * slot;
        slab[start + 32..start + 36].copy_from_slice(&invalid.to_be_bytes());
        // SAFETY: full valid allocations, intentionally invalid header length must reject before copying.
        assert!(!unsafe {
            copy_bytes(
                &view,
                slab.as_ptr(),
                slab.len(),
                slot as u32,
                39,
                output.as_mut_ptr(),
                1,
            )
        });
    }
}

#[test]
fn prefetch_preserves_near_future_and_straddling_bank() {
    const MIB: u64 = 1 << 20;
    for straddling in [false, true] {
        let c = &mut Cache::default();
        for i in 0..BANKS {
            let offset = if straddling && i == 15 {
                48 * MIB - 1
            } else if straddling && i >= 16 {
                (48 + i as u64 - 16) * MIB
            } else {
                i as u64 * MIB
            };
            let bytes = if straddling && i == 15 { 2 } else { 1 };
            let r = c.begin(256 * MIB, offset, bytes, RotorFSCacheExplicitDemand as u32);
            assert_eq!(r.length, bytes);
            let banks = reserve(c, 1);
            assert!(c.publish(banks[0] as usize, offset, bytes as u32, false));
            c.complete();
        }
        c.high_water = 0;
        let r = c.begin(
            256 * MIB,
            16 * MIB,
            RANGE_BYTES,
            RotorFSCacheExplicitPrefetch as u32,
        );
        assert_eq!(r.length != 0, straddling);
        if straddling {
            assert!(c.contains(0) && c.contains(48 * MIB - 1));
            assert!(!c.contains(49 * MIB));
            assert_eq!(c.stream_count as usize, RANGE_BANKS);
        } else {
            assert!(!c.in_flight);
            assert_eq!(c.high_water, 0);
            assert!(c.states.iter().all(|s| *s == RotorFSCacheReady as u8));
            assert!(c.owned.iter().all(|b| !b));
        }
        invariant(c);
    }
}

#[test]
fn batch_banks_keep_entry_identity_and_ordinary_range_limit() {
    let c = &mut Cache::default();
    c.select(99, 0, 0);
    fill(c, 0);
    let original = c.prepare(0, true).1.unwrap().bank;
    assert!(c.covers(0, 4096));
    let entries: Vec<_> = (0..12)
        .map(|i| crate::protocol::ReadBatchEntry {
            handle: 100 + i,
            offset: 7,
            length: 4096,
        })
        .collect();
    let banks = c.reserve_batch(12).unwrap();
    invariant(c);
    assert!(!banks.contains(&original));
    assert_eq!(c.stream_count, 0);
    // One successor may be requested behind the in-flight batch, never a third.
    let next = c.reserve_batch(1).unwrap();
    assert!(!banks.contains(&next[0]) && next[0] != original);
    assert!(c.reserve_batch(1).is_none());
    invariant(c);
    assert_eq!(
        c.begin(1 << 30, 0, RANGE_BYTES, RotorFSCacheDemand as u32)
            .length,
        0
    );
    assert!(c.finish_batch(&entries, &banks));
    // The requested successor still holds the CQ against any stream range.
    assert!(c.in_flight && !c.producing());
    assert_eq!(
        c.begin(1 << 30, 0, RANGE_BYTES, RotorFSCacheDemand as u32)
            .length,
        0
    );
    c.release_batch(&banks);
    invariant(c);
    let successor = crate::protocol::ReadBatchEntry {
        handle: 300,
        offset: 7,
        length: 4096,
    };
    assert!(c.finish_batch(&[successor], &next[..1]));
    assert!(!c.in_flight);
    c.release_batch(&next[..1]);
    invariant(c);
    c.select(99, 0, 0);
    assert_eq!(c.prepare(0, true).1.unwrap().bank, original);
    for (entry, bank) in entries.iter().zip(banks) {
        c.select(entry.handle, 7, 0);
        assert!(c.covers(7, 4096));
        assert!(!c.covers(7, 4097));
        assert_eq!(c.prepare(7, true).1.unwrap().bank, bank);
        assert!(!c.speculative[bank as usize]);
    }
    c.select(200, 0, 0);
    assert_eq!(
        c.begin(1 << 30, 0, 32 << 20, RotorFSCacheDemand as u32)
            .length,
        24 << 20
    );
    assert_eq!(c.stream_count, 8);
    invariant(c);
}
#[test]
fn failed_batch_banks_stay_quarantined_until_retired_restart() {
    let c = &mut Cache::default();
    c.select(10, 0, 0);
    assert!(c.reserve_batch(13).is_none());
    let banks = c.reserve_batch(12).unwrap();
    // A preflight error, partial post, malformed response or failed CQ leaves
    // exactly this state. Neither cache drain nor another demand may reuse it.
    c.drain();
    assert!(c.reserve_batch(1).is_none());
    assert_eq!(c.begin(1 << 30, 0, 1, RotorFSCacheDemand as u32).length, 0);
    for &bank in &banks {
        assert!(c.owned[bank as usize]);
        assert_eq!(c.states[bank as usize] as u64, RotorFSCacheReserved);
    }
    invariant(c);
    // Restart is called only after joined foreground owners and QP retirement.
    c.reset();
    invariant(c);
    assert!(c.reserve_batch(12).is_some());
}

#[test]
fn completed_batch_keeps_twelve_banks_owned_across_successor_and_target_retirement() {
    let c = &mut Cache::default();
    let entries: Vec<_> = (0..12)
        .map(|index| crate::protocol::ReadBatchEntry {
            handle: 10,
            offset: index * 4096,
            length: 4096,
        })
        .collect();
    let old = c.reserve_batch(12).unwrap();
    assert!(c.finish_batch(&entries, &old));
    assert!(!c.in_flight);
    invariant(c);
    assert!(!c.retire_handle(10));
    for &bank in &old {
        assert!(c.owned[bank as usize]);
        assert_eq!(c.handles[bank as usize], 10);
        assert_eq!(c.states[bank as usize] as u64, RotorFSCacheReady);
    }
    let next = c.reserve_batch(12).unwrap();
    assert!(next.iter().all(|bank| !old.contains(bank)));
    invariant(c);
    c.release_batch(&old);
    assert!(c.in_flight);
    for &bank in &next {
        assert!(c.owned[bank as usize]);
        assert_eq!(c.states[bank as usize] as u64, RotorFSCacheReserved);
    }
    invariant(c);
    // A partial successor failure has no release path: even targeted retirement
    // cannot reclaim its posted/unposted reservations before QP destruction.
    c.retire_handle(10);
    assert!(next.iter().all(|&bank| c.owned[bank as usize]));
}

#[test]
fn copied_batch_advances_selected_stream_before_initial_prefetch() {
    let c = &mut Cache::default();
    c.select(10, 0, 1 << 20);
    let entries = [crate::protocol::ReadBatchEntry {
        handle: 10,
        offset: 0,
        length: 1 << 20,
    }];
    let banks = c.reserve_batch(1).unwrap();
    assert!(c.finish_batch(&entries, &banks[..1]));
    c.release_batch(&banks[..1]);
    let range = c.begin(1 << 30, 0, 0, RotorFSCachePrefetch as u32);
    assert_eq!((range.offset, range.length), (1 << 20, 1 << 20));
}

#[test]
fn batches_evict_consumed_history_before_unread_read_ahead() {
    let c = &mut Cache::default();
    c.select(10, 0, 2 * RANGE_BYTES);
    // An older speculative window that its stream has not reached yet.
    assert_eq!(
        c.begin(
            1 << 30,
            RANGE_BYTES,
            RANGE_BYTES,
            RotorFSCacheExplicitPrefetch as u32
        )
        .length,
        RANGE_BYTES
    );
    let window = reserve(c, RANGE_BANKS as u32);
    for (i, bank) in window.iter().enumerate() {
        assert!(c.publish(
            *bank as usize,
            RANGE_BYTES + i as u64 * BANK_BYTES,
            BANK_BYTES as u32,
            false
        ));
    }
    c.complete();
    // Newer demand data behind it, already consumed, and past it; one range
    // stays free.
    fill(c, 0);
    for i in 2..(BANKS / RANGE_BANKS - 1) as u64 {
        fill(c, i * RANGE_BYTES);
    }
    // Another file's batch needs every free bank and some demand banks.
    c.select(20, 0, 0);
    let free = RANGE_BANKS;
    assert_eq!(c.ready as usize, BANKS - free);
    let banks = c.reserve_batch(free + RANGE_BANKS - 4).unwrap();
    assert!(window.iter().all(|bank| !banks.contains(bank)));
    invariant(c);
}

fn stream(c: &mut Cache, offset: u64, mode: u64) -> Vec<u32> {
    let range = c.begin(1 << 40, offset, RANGE_BYTES, mode as u32);
    assert_eq!((range.offset, range.length), (offset, RANGE_BYTES));
    let banks = reserve(c, RANGE_BANKS as u32);
    for (i, bank) in banks.iter().enumerate() {
        assert!(c.publish(
            *bank as usize,
            offset + i as u64 * BANK_BYTES,
            BANK_BYTES as u32,
            false
        ));
    }
    c.complete();
    banks
}

#[test]
fn demand_evicts_consumed_data_before_recent_unread_read_ahead_until_it_idles() {
    let c = &mut Cache::default();
    c.select(10, 0, 2 * RANGE_BYTES);
    // The oldest banks: a window its stream has only partly read.
    let window = stream(c, 0, RotorFSCacheExplicitPrefetch);
    assert_eq!(c.prepare(0, true).0, RotorFSCacheHit as u32);
    // SAFETY: fixture owns the condition-equivalent exclusive cache and pin.
    assert_eq!(unsafe { consumed(c, 0, 1 << 20) }, 1 << 20);
    c.select(20, 0, 0);
    let full = (BANKS / RANGE_BANKS) as u64;
    for pass in 0..full - 1 {
        stream(c, pass * RANGE_BYTES, RotorFSCacheExplicitDemand);
    }
    // No free bank remains; age alone would recycle the window first.
    let fresh = stream(c, (full - 1) * RANGE_BYTES, RotorFSCacheDemand);
    assert!(fresh.iter().all(|bank| !window.contains(bank)));
    invariant(c);
    // Protection lasts 2 * BANKS touches after publication, RANGE_BANKS per
    // stream, then lapses.
    let lapse = (2 * BANKS / RANGE_BANKS) as u64;
    for pass in full..lapse - 1 {
        let banks = stream(c, pass * RANGE_BYTES, RotorFSCacheDemand);
        assert!(
            banks.iter().all(|bank| !window.contains(bank)),
            "pass {pass}"
        );
    }
    let mut evicted = false;
    for pass in lapse - 1..2 * lapse {
        let banks = stream(c, pass * RANGE_BYTES, RotorFSCacheDemand);
        evicted |= banks.iter().any(|bank| window.contains(bank));
    }
    assert!(evicted);
    invariant(c);
}

#[test]
fn read_through_read_ahead_is_evicted_before_the_unread_window_front() {
    let c = &mut Cache::default();
    c.select(10, 0, 2 * RANGE_BYTES);
    let front = stream(c, 0, RotorFSCacheExplicitPrefetch);
    for pass in 1..(BANKS / RANGE_BANKS) as u64 {
        stream(c, pass * RANGE_BYTES, RotorFSCacheExplicitPrefetch);
    }
    // Read the first bank completely; pinning makes it the newest bank.
    assert_eq!(c.prepare(0, true).0, RotorFSCacheHit as u32);
    // SAFETY: fixture owns the condition-equivalent exclusive cache and pin.
    assert_eq!(unsafe { consumed(c, 0, BANK_BYTES as usize) }, BANK_BYTES);
    c.select(20, 0, 0);
    let range = c.begin(1 << 40, 0, BANK_BYTES, RotorFSCacheDemand as u32);
    assert_eq!(range.length, BANK_BYTES);
    let bank = reserve(c, 1)[0];
    assert_eq!(bank, front[0]);
    c.complete();
    invariant(c);
}

#[test]
fn read_ahead_shares_another_files_consumed_and_demand_banks_but_not_unread_windows() {
    let c = &mut Cache::default();
    c.select(20, 0, 2 * RANGE_BYTES);
    let read = stream(c, 0, RotorFSCacheExplicitPrefetch);
    let demand = stream(c, RANGE_BYTES, RotorFSCacheExplicitDemand);
    let unread = (BANKS / RANGE_BANKS - 2) as u64;
    for pass in 2..2 + unread {
        stream(c, pass * RANGE_BYTES, RotorFSCacheExplicitPrefetch);
    }
    for (index, &bank) in read.iter().enumerate() {
        let offset = index as u64 * BANK_BYTES;
        assert_eq!(c.prepare(offset, true).1.unwrap().bank, bank);
        // SAFETY: fixture owns the condition-equivalent exclusive cache and pin.
        let fresh = unsafe { consumed(c, offset, BANK_BYTES as usize) };
        assert_eq!(fresh, BANK_BYTES);
    }
    // No bank is free. Another file's first window takes the demand banks,
    // oldest first; a third file's then takes the read-through read-ahead.
    c.select(10, 0, RANGE_BYTES);
    assert_eq!(stream(c, 0, RotorFSCachePrefetch), demand);
    c.select(30, 0, RANGE_BYTES);
    assert_eq!(stream(c, 0, RotorFSCachePrefetch), read);
    // Only unread windows remain: a fourth stream evicts none of them.
    c.select(40, 0, RANGE_BYTES);
    assert_eq!(
        c.begin(1 << 40, 0, 0, RotorFSCachePrefetch as u32).length,
        0
    );
    assert!(!c.in_flight && c.ready == BANKS as u32);
    assert!(c.covers_file(20, 2 * RANGE_BYTES, (unread * RANGE_BYTES) as usize));
    assert!(c.covers_file(10, 0, RANGE_BYTES as usize));
    assert!(c.covers_file(30, 0, RANGE_BYTES as usize));
    invariant(c);
}

#[test]
fn read_ahead_leaves_another_files_unread_front_after_its_protection_lapses() {
    let c = &mut Cache::default();
    c.select(20, 0, 2 * RANGE_BYTES);
    let front = stream(c, 0, RotorFSCacheExplicitPrefetch);
    c.select(10, 0, 2 * RANGE_BYTES);
    let rest = (BANKS / RANGE_BANKS - 1) as u64;
    for pass in 0..rest {
        stream(c, pass * RANGE_BYTES, RotorFSCacheExplicitPrefetch);
    }
    // Foreground hits on file 10 age file 20's window past its protection.
    for _ in 0..2 * BANKS {
        assert_eq!(c.prepare(0, true).0, RotorFSCacheHit as u32);
    }
    let lapsed = |c: &Cache, bank: u32| c.unread(bank as usize) && !c.victim_rank(bank as usize).0;
    assert!(front.iter().all(|&bank| lapsed(c, bank)));
    // No bank is free and every window is unread: a third file's read-ahead
    // takes none of them, however old.
    c.select(30, 0, RANGE_BYTES);
    assert_eq!(
        c.begin(1 << 40, 0, 0, RotorFSCachePrefetch as u32).length,
        0
    );
    assert!(!c.in_flight && c.ready == BANKS as u32);
    assert!(c.covers_file(20, 0, RANGE_BYTES as usize));
    // Demand still reclaims the lapsed window, oldest first.
    assert_eq!(stream(c, 0, RotorFSCacheDemand), front);
    assert!(c.covers_file(10, 0, (rest * RANGE_BYTES) as usize));
    invariant(c);
}

#[test]
fn streams_share_the_pool_in_whole_banks_and_any_dense_run_streams() {
    const MIB: u64 = 1 << 20;
    assert_eq!(BANKS as u64 * BANK_BYTES, 144 * MIB);
    for (sharers, window) in [
        (0, 144),
        (1, 144),
        (2, 72),
        (3, 48),
        (4, 36),
        (5, 27),
        (7, 18),
    ] {
        assert_eq!(pool_share(sharers), window * MIB, "{sharers} streams");
    }
    // Never zero, so read-ahead stays on however many files stream.
    assert_eq!(pool_share(BANKS + 1), BANK_BYTES);
    // Any dense run streams, so streams that start together can all ramp.
    for (ahead, streaming) in [(0, false), (MIB, true), (12 * MIB, true), (48 * MIB, true)] {
        assert_eq!(streams(ahead), streaming, "{ahead}");
    }
}

#[test]
fn read_ahead_recycles_its_own_history_before_another_files_older_banks() {
    let c = &mut Cache::default();
    c.select(20, 0, 0);
    let older = (BANKS / RANGE_BANKS - 1) as u64;
    for pass in 0..older {
        stream(c, pass * RANGE_BYTES, RotorFSCacheDemand);
    }
    c.select(10, 0, RANGE_BYTES);
    let own = stream(c, 0, RotorFSCacheDemand);
    // SAFETY: fixture owns the condition-equivalent exclusive cache.
    unsafe { read_progress(c, RANGE_BYTES) };
    assert_eq!(stream(c, RANGE_BYTES, RotorFSCachePrefetch), own);
    assert!(c.covers_file(20, 0, (older * RANGE_BYTES) as usize));
    invariant(c);
}

#[test]
fn file_coverage_checks_leave_the_selection_and_frontier_alone() {
    let c = &mut Cache::default();
    c.select(10, 0, 0);
    fill(c, 0);
    c.select(20, 5 << 20, RANGE_BYTES);
    assert!(c.covers_file(10, 1 << 20, 1 << 20));
    assert!(!c.covers(1 << 20, 1 << 20));
    assert_eq!(
        (c.handle, c.high_water, c.ahead),
        (20, 5 << 20, RANGE_BYTES)
    );
}

#[test]
fn read_ahead_takes_a_shorter_range_when_the_pool_is_short() {
    let c = &mut Cache::default();
    // Another file's unread windows hold all but one range.
    c.select(20, 0, 2 * RANGE_BYTES);
    for pass in 0..(BANKS / RANGE_BANKS - 1) as u64 {
        stream(c, pass * RANGE_BYTES, RotorFSCacheExplicitPrefetch);
    }
    c.select(10, 0, RANGE_BYTES);
    let range = c.begin(1 << 40, 0, 0, RotorFSCachePrefetch as u32);
    assert_eq!((range.offset, range.length), (0, RANGE_BYTES));
    let banks = reserve(c, RANGE_BANKS as u32);
    for (i, bank) in banks.iter().enumerate() {
        assert!(c.publish(
            *bank as usize,
            i as u64 * BANK_BYTES,
            BANK_BYTES as u32,
            false
        ));
    }
    c.complete();
    // A new file can only reclaim nothing: every bank is someone's unread
    // read-ahead. Demand still refuses a partial range.
    c.select(30, 0, RANGE_BYTES);
    assert_eq!(
        c.begin(1 << 40, 0, 0, RotorFSCachePrefetch as u32).length,
        0
    );
    // File 10 reads four banks through and keeps the last one pinned, as a
    // copy does: half its window is free but only three banks are reusable,
    // so the refill takes those three instead of waiting for a fourth.
    c.select(10, 0, RANGE_BYTES);
    for i in 0..4 {
        let at = i * BANK_BYTES;
        assert_eq!(c.prepare(at, true).0, RotorFSCacheHit as u32);
        // SAFETY: exclusive fixture cache; current pin is this bank.
        unsafe {
            consumed(c, at, BANK_BYTES as usize);
            read_progress(c, at + BANK_BYTES);
        }
    }
    let mut owners = Vec::new();
    c.window_owners(&mut owners);
    assert_eq!(owners, vec![20]);
    let range = c.begin(1 << 40, 0, 0, RotorFSCachePrefetch as u32);
    assert_eq!((range.offset, range.length), (RANGE_BYTES, 3 * BANK_BYTES));
    invariant(c);
}

/// The volume concurrency suite lays each reader's cache out with its own
/// copy of the bank count, which Core's header does not declare; this holds
/// the copy to the reader's.
#[test]
fn the_volume_suite_lays_out_every_cache_bank() {
    let source = include_str!("../../Tests/RotorFSVolumeVerbs.swift");
    let line = format!("\nlet cacheBankCount = {TLRemoteReaderCacheBankCount}\n");
    assert!(
        source.contains(&line),
        "Tests/RotorFSVolumeVerbs.swift lacks{line}"
    );
}
