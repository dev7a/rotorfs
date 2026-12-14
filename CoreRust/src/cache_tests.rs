//! Cache invariants and byte-copy bounds through the internal implementation.
use super::*;
use crate::protocol;
use proptest::prelude::*;
/// The slab under a test cache's pool, a byte for each slot: these tests
/// move slots and never touch what they hold.
static SLAB: [u8; SLOTS] = [0; SLOTS];
/// A cache with its pool, as a lane's first transaction leaves it.
fn pooled() -> Cache {
    let mut c = Cache::default();
    assert!(c.pool(SLAB.as_ptr().cast_mut(), SLOTS, 1).is_some());
    c
}
fn pool(c: &Cache) -> Arc<Pool> {
    Arc::clone(&c.pool.as_ref().unwrap().pool)
}
/// The slots of the pool beyond every bank's full table: the lane's, for
/// its receives, a write's cells and control cells.
const SPARE: usize = SLOTS - BANKS * CELLS;
/// A cell's slot in a lane's slab, and where a cell's payload starts in it.
const SLOT: usize = protocol::TLShareCellSlotBytes as usize;
/// The slots a bank of `length` bytes holds: one for each cell.
fn cells(length: u32) -> usize {
    cell::cells(u64::from(length)) as usize
}
/// Takes `count` slots from the cache's pool, as the lane's link does for
/// the receives a read's cells land in.
fn take(c: &Cache, count: usize) -> Vec<u16> {
    let mut slots = vec![0; count];
    assert!(pool(c).take(&mut slots));
    slots
}
/// Publishes as a read does: with slots it took from the pool. A refused
/// publication leaves them with the read, which gives them back.
fn publish(c: &mut Cache, bank: usize, offset: u64, length: u32, stopped: bool) -> bool {
    let slots = take(c, cells(length));
    let published = c.publish(bank, offset, length, stopped, &slots);
    if !published {
        pool(c).give(&slots);
    }
    published
}
/// Finishes a batch as its transaction does: with the slots its cells
/// landed in, each entry's after the one before it.
fn finish(c: &mut Cache, entries: &[protocol::ReadBatchEntry], banks: &[u32]) -> bool {
    let slots = take(c, entries.iter().map(|entry| cells(entry.length)).sum());
    let finished = c.finish_batch(entries, banks, &slots);
    if !finished {
        pool(c).give(&slots);
    }
    finished
}
/// Pins the bank that holds `offset` and names it.
fn pin(c: &mut Cache, offset: u64) -> u32 {
    let (status, view) = c.prepare(offset, true);
    assert_eq!(status, RotorFSCacheHit as u32);
    // The view is the pinned bank's table as it stands.
    assert_eq!(view.unwrap().slots, c.tables[c.current as usize]);
    c.current
}
/// Every slot is in one place: free, in one bank's table, or among `held`,
/// which a transaction holds. A published bank's table holds one slot for
/// each cell, and no other bank's holds any. No slot is in two tables or
/// in a table and held, and the rest are as many as the pool has free; the
/// pool itself refuses a slot given twice.
fn conserved(c: &Cache, held: &[u16]) {
    let Some(bound) = &c.pool else {
        assert!(held.is_empty() && c.held.iter().all(|held| *held == 0));
        return;
    };
    let mut seen = [false; SLOTS];
    let mut once = |slot: u16| assert!(!mem::replace(&mut seen[slot as usize], true), "{slot}");
    held.iter().for_each(|slot| once(*slot));
    let mut tabled = 0;
    for bank in 0..BANKS {
        let published = matches!(
            c.states[bank] as u64,
            RotorFSCacheReady | RotorFSCacheCurrent
        );
        let expected = if published { cells(c.lengths[bank]) } else { 0 };
        assert_eq!(c.held[bank] as usize, expected, "bank {bank}");
        c.tables[bank][..expected]
            .iter()
            .for_each(|slot| once(*slot));
        tabled += expected;
    }
    assert_eq!(bound.pool.free() + held.len() + tabled, SLOTS);
}
fn invariant(c: &Cache) {
    conserved(c, &[]);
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
                assert!(
                    c.stream_banks[..c.stream_count as usize].contains(&(bank as u32))
                        || c.staged_banks[..c.staged_count as usize].contains(&(bank as u32))
                );
            }
        }
    }
    assert_eq!((ready, current), (c.ready, u32::from(c.current_ready)));
    if c.current_ready {
        assert_eq!(c.states[c.current as usize], RotorFSCacheCurrent as u8);
    }
    assert!(c.stream_cursor <= c.stream_count && c.stream_count <= RANGE_BANKS as u32);
    assert!(c.staged_count <= RANGE_BANKS as u32);
    if c.stream_count != 0 {
        assert_eq!(owned, c.stream_count + c.staged_count);
    } else {
        assert_eq!(c.staged_count, 0);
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
        assert!(publish(
            c,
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
    let c = &mut pooled();
    c.select(10, 0, 0);
    let first = c.begin(1 << 30, 0, 1024, RotorFSCacheDemand as u32);
    assert_eq!(first.handle, 10);
    let banks = reserve(c, 1);
    c.select(20, 0, 0);
    assert_eq!(
        c.begin(1 << 30, 0, 1024, RotorFSCacheDemand as u32).length,
        0
    );
    assert!(publish(c, banks[0] as usize, 0, 1024, false));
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
    assert!(publish(c, banks[0] as usize, 0, 1024, false));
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
fn predicted_page_is_exact_evictable_and_never_opens_a_window() {
    let c = &mut pooled();
    let page = 16384;
    let next = 1 << 20;
    let mode = RotorFSCachePrefetch as u32;
    c.select(7, 0, 0);
    c.next_page = Some((next, page));
    assert_eq!(c.begin(next + page as u64 - 1, 0, 0, mode).length, 0);
    assert!(!c.speculates());
    c.next_page = Some((next, page));
    let r = c.begin(next + page as u64, 0, 0, mode);
    assert_eq!((r.handle, r.offset, r.length), (7, next, page as u64));
    assert!(c.begin_staged(RANGE_BYTES).is_none());
    let bank = reserve(c, 1)[0] as usize;
    assert!(publish(c, bank, next, page as u32, false));
    c.complete();
    assert!(!c.speculates());
    assert_eq!(c.high_water, 0);
    let mut owners = HandleSet::default();
    c.window_owners(9, &mut owners);
    assert_eq!(owners.len(), 0);
    assert!(c.covers(next, page));
    for offset in [next, next - 4096] {
        c.next_page = Some((offset, page));
        assert_eq!(c.begin(RANGE_BYTES, 0, 0, mode).length, 0);
    }
    assert!(!c.retire_handle(7));
    assert!(!c.contains(next));
    invariant(c);
}

#[test]
fn predicted_page_never_evicts_same_handle_unread_speculative_banks() {
    let c = &mut pooled();
    let page = 16384;
    let mode = RotorFSCachePrefetch as u32;
    let file_size = 1 << 30;
    // Fill every bank in the pool with unread speculative banks of handle 7,
    // all placed past the future guard so `reusable` would be true for an
    // ordinary prefetch, leaving zero free or already-read banks.
    c.select(7, 0, 0);
    let base = 256 * BANK_BYTES;
    for i in 0..BANKS {
        let off = base + i as u64 * BANK_BYTES;
        let r = c.begin(
            file_size,
            off,
            BANK_BYTES,
            RotorFSCacheExplicitPrefetch as u32,
        );
        assert_eq!(r.length, BANK_BYTES);
        let bank = reserve(c, 1)[0] as usize;
        assert!(publish(c, bank, off, BANK_BYTES as u32, false));
        c.complete();
    }
    assert_eq!(c.ready, BANKS as u32);
    // Every bank is unread (`self.unread(bank) == true`); a predicted page
    // must decline rather than evicting any of them.
    c.next_page = Some((1 << 20, page));
    assert_eq!(c.begin(file_size, 0, 0, mode).length, 0);
    assert!(!c.speculates());
    invariant(c);
}

#[test]
fn handle_retirement_preserves_another_files_pin_and_waits_for_matching_dma() {
    let c = &mut pooled();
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
    let pinned = pin(c, 0);
    assert!(c.retire_handle(10));
    assert!(c.owned[owned]);
    assert_eq!(c.states[owned] as u64, RotorFSCacheReserved);
    assert_eq!(c.current, pinned);
    assert!(c.current_ready && c.covers(0, RANGE_BYTES as usize));
    invariant(c);
    // The admitted producer can still publish after the first retirement pass.
    assert!(publish(c, owned, RANGE_BYTES, BANK_BYTES as u32, false));
    c.complete();
    assert!(!c.retire_handle(10));
    assert!(!c.handles.contains(&10));
    assert_eq!(c.current, pinned);
    assert!(c.current_ready && c.covers(0, RANGE_BYTES as usize));
    invariant(c);
}

#[test]
fn handle_retirement_never_releases_unpublished_batch_banks_with_old_tags() {
    let c = &mut pooled();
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
    assert!(finish(c, &entries, &banks));
    c.release_batch(&banks);
    c.select(40, 0, 0);
    assert!(c.covers(0, 12 * 4096));
    invariant(c);
}
#[test]
fn only_newly_consumed_speculative_bytes_receive_credit() {
    let c = &mut pooled();
    c.select(7, 0, 1024);
    assert_eq!(
        c.begin(4096, 0, 0, RotorFSCachePrefetch as u32).length,
        1024
    );
    let banks = reserve(c, 1);
    assert!(publish(c, banks[0] as usize, 0, 1024, false));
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
    let c = &mut pooled();
    for index in 0..BANKS {
        c.select(1, index as u64 * TLRangePayloadBytes as u64, 0);
        let r = c.begin(
            128 * TLRangePayloadBytes as u64,
            index as u64 * TLRangePayloadBytes as u64,
            TLRangePayloadBytes as u64,
            RotorFSCacheDemand as u32,
        );
        let banks = reserve(c, 1);
        assert!(publish(
            c,
            banks[0] as usize,
            r.offset,
            r.length as u32,
            false
        ));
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
    let c = &mut pooled();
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
    let pinned = c.current;
    assert_eq!(view.slots, c.tables[pinned as usize]);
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
    assert!(publish(
        c,
        banks[0] as usize,
        range.offset,
        BANK_BYTES as u32,
        false
    ));
    assert!(!rearm(c, &banks));
    invariant(c);
    c.drain();
    assert_eq!((c.ready, c.current_ready, c.in_flight), (0, false, true));
    assert!(publish(
        c,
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
    assert!(!publish(c, banks[0] as usize, 0, 1, true));
    c.complete();
    invariant(c);
}
#[test]
fn frontier_saturation() {
    let c = &mut pooled();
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
    assert_eq!(c.ahead, 3 * RANGE_BYTES);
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
        assert!(publish(c, banks[0] as usize, r.offset, 1, false));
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
        let c = &mut pooled();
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
                        let offset = range.offset + u64::from(at) * BANK_BYTES;
                        // A reserved bank's read always finds its slots in
                        // the pool; no other bank is published.
                        let (bank, length) = (bank as usize, BANK_BYTES as u32);
                        if c.states[bank] as u64 == RotorFSCacheReserved {
                            prop_assert!(publish(c, bank, offset, length, false));
                        } else {
                            prop_assert!(!c.publish(bank, offset, length, false, &[]));
                        }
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
    let slot = SLOT;
    let payload = PAYLOAD as usize;
    let header = HEADER;
    let mut slab = vec![0; slot * CELLS * 2];
    // The bank's cells in slots out of slab order, as they landed.
    let view = CopyView {
        offset: 39,
        length: ((CELLS - 1) * payload + 17) as u32,
        slots: std::array::from_fn(|i| (2 * CELLS - 1 - 2 * i) as u16),
        ..CopyView::default()
    };
    for i in 0..CELLS {
        let start = view.slots[i] as usize * slot;
        let n = if i == CELLS - 1 { 17 } else { payload };
        slab[start + 40..start + 44].copy_from_slice(&(n as u32).to_be_bytes());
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
            None,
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
        // A slot holds a whole cell.
        (protocol::TLShareCellBytes as u32 - 1, 39, 1, slab.len()),
        (slot as u32, 38, 1, slab.len()),
        (slot as u32, 39, view.length as usize + 1, slab.len()),
        (slot as u32, 39, 1, 1),
    ] {
        // SAFETY: each invalid range must be rejected before accessing storage.
        assert!(!unsafe {
            copy_bytes(
                &view,
                None,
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
            ..CopyView::default()
        },
        CopyView {
            offset: u64::MAX,
            length: 2,
            ..CopyView::default()
        },
        CopyView {
            offset: 0,
            length: 7,
            ..CopyView::default()
        },
        CopyView {
            offset: 9,
            length: 8,
            ..CopyView::default()
        },
    ] {
        let mut output = [0xa5; 32];
        // SAFETY: invalid geometry must reject before copying; both allocations
        // remain live and disjoint even for overflowing or zero-progress views.
        assert!(!unsafe {
            copy_bytes(
                &view,
                None,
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
    // A slot of exactly a cell is enough.
    let mut packed = vec![0; protocol::TLShareCellBytes as usize];
    packed[40..44].copy_from_slice(&5_u32.to_be_bytes());
    packed[header..header + 5].copy_from_slice(b"cells");
    let one = CopyView {
        offset: 8,
        length: 5,
        ..CopyView::default()
    };
    let mut output = [0xa5; 5];
    // SAFETY: the one-slot slab holds the view's cell; the output is distinct.
    assert!(unsafe {
        copy_bytes(
            &one,
            None,
            packed.as_ptr(),
            packed.len(),
            packed.len() as u32,
            8,
            output.as_mut_ptr(),
            5,
        )
    });
    assert_eq!(&output, b"cells");
    for invalid in [0_u32, PAYLOAD as u32 + 1, u32::MAX] {
        let start = view.slots[0] as usize * slot;
        slab[start + 40..start + 44].copy_from_slice(&invalid.to_be_bytes());
        // SAFETY: full valid allocations, intentionally invalid header length must reject before copying.
        assert!(!unsafe {
            copy_bytes(
                &view,
                None,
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
        let c = &mut pooled();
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
            assert!(publish(c, banks[0] as usize, offset, bytes as u32, false));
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
    let c = &mut pooled();
    c.select(99, 0, 0);
    fill(c, 0);
    let original = pin(c, 0);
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
    assert!(finish(c, &entries, &banks));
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
    assert!(finish(c, &[successor], &next[..1]));
    assert!(!c.in_flight);
    c.release_batch(&next[..1]);
    invariant(c);
    c.select(99, 0, 0);
    assert_eq!(pin(c, 0), original);
    for (entry, bank) in entries.iter().zip(banks) {
        c.select(entry.handle, 7, 0);
        assert!(c.covers(7, 4096));
        assert!(!c.covers(7, 4097));
        assert_eq!(pin(c, 7), bank);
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
    let c = &mut pooled();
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
    let c = &mut pooled();
    let entries: Vec<_> = (0..12)
        .map(|index| crate::protocol::ReadBatchEntry {
            handle: 10,
            offset: index * 4096,
            length: 4096,
        })
        .collect();
    let old = c.reserve_batch(12).unwrap();
    assert!(finish(c, &entries, &old));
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
    let c = &mut pooled();
    c.select(10, 0, 1 << 20);
    let entries = [crate::protocol::ReadBatchEntry {
        handle: 10,
        offset: 0,
        length: 1 << 20,
    }];
    let banks = c.reserve_batch(1).unwrap();
    assert!(finish(c, &entries, &banks[..1]));
    c.release_batch(&banks[..1]);
    let range = c.begin(1 << 30, 0, 0, RotorFSCachePrefetch as u32);
    assert_eq!((range.offset, range.length), (1 << 20, 1 << 20));
}

#[test]
fn batches_evict_consumed_history_before_unread_read_ahead() {
    let c = &mut pooled();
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
        assert!(publish(
            c,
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
        assert!(publish(
            c,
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
    let c = &mut pooled();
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
    let c = &mut pooled();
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
    let c = &mut pooled();
    c.select(20, 0, 2 * RANGE_BYTES);
    let read = stream(c, 0, RotorFSCacheExplicitPrefetch);
    let demand = stream(c, RANGE_BYTES, RotorFSCacheExplicitDemand);
    let unread = (BANKS / RANGE_BANKS - 2) as u64;
    for pass in 2..2 + unread {
        stream(c, pass * RANGE_BYTES, RotorFSCacheExplicitPrefetch);
    }
    for (index, &bank) in read.iter().enumerate() {
        let offset = index as u64 * BANK_BYTES;
        assert_eq!(pin(c, offset), bank);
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
    let c = &mut pooled();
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
    for (ahead, streaming) in [
        (0, false),
        (MIB, true),
        (12 * MIB, true),
        (48 * MIB, true),
        (72 * MIB, true),
    ] {
        assert_eq!(streams(ahead), streaming, "{ahead}");
    }
}

#[test]
fn read_ahead_recycles_its_own_history_before_another_files_older_banks() {
    let c = &mut pooled();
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
    let c = &mut pooled();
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
    let c = &mut pooled();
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
        assert!(publish(
            c,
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
    let mut owners = HandleSet::default();
    c.window_owners(10, &mut owners);
    assert_eq!(owners.len(), 1);
    assert!(owners.contains(20));
    let range = c.begin(1 << 40, 0, 0, RotorFSCachePrefetch as u32);
    assert_eq!((range.offset, range.length), (RANGE_BYTES, 3 * BANK_BYTES));
    invariant(c);
}

/// A demand range over a full cache, as a stream read runs it. The banks it
/// recycles return their slots when it reserves them, the read holds the
/// slots its cells landed in, and a published bank takes its group's.
#[test]
fn a_read_holds_its_slots_until_its_bank_is_published() {
    let c = &mut pooled();
    for handle in 10..(10 + BANKS / RANGE_BANKS) as u64 {
        c.select(handle, 0, 0);
        fill(c, 0);
    }
    // Every bank is full: only the lane's own slots are free.
    assert_eq!(pool(c).free(), SPARE);
    c.select(99, 0, 0);
    let range = c.begin(1 << 30, 0, RANGE_BYTES, RotorFSCacheExplicitDemand as u32);
    assert_eq!(range.length, RANGE_BYTES);
    // Every recycled bank's slots are free before the read takes any.
    assert_eq!(pool(c).free(), SPARE + RANGE_BANKS * CELLS);
    invariant(c);
    let banks: Vec<usize> = reserve(c, RANGE_BANKS as u32)
        .iter()
        .map(|bank| *bank as usize)
        .collect();
    // Two groups landed: the read holds the slots of both.
    let mut held = take(c, 2 * CELLS);
    conserved(c, &held);
    // A bank takes a slot for each cell, no fewer and no more.
    let full = BANK_BYTES as u32;
    assert!(!c.publish(banks[0], 0, full, false, &held[..CELLS - 1]));
    assert!(!c.publish(banks[0], 0, full, false, &held[..CELLS + 1]));
    conserved(c, &held);
    // The first group verified: its bank takes its slots, in order.
    let group: Vec<u16> = held.drain(..CELLS).collect();
    assert!(c.publish(banks[0], 0, full, false, &group));
    assert_eq!(c.tables[banks[0]][..], group[..]);
    conserved(c, &held);
    // The second did not: its slots go back, its bank is released and
    // rearmed, and the retry's cells take slots again.
    pool(c).give(&held);
    c.release(&[banks[1] as u32]);
    conserved(c, &[]);
    assert!(rearm(c, &[banks[1] as u32]));
    held = take(c, CELLS);
    conserved(c, &held);
    // A short bank takes only the slots its cells fill.
    let short = PAYLOAD as u32 + 1;
    let group: Vec<u16> = held.drain(..cells(short)).collect();
    assert!(c.publish(banks[1], BANK_BYTES, short, false, &group));
    assert_eq!(c.held[banks[1]] as usize, cells(short));
    conserved(c, &held);
    // A refused publication releases the bank and leaves the slots with the
    // read, which gives back what it holds when it fails.
    held.extend(take(c, 1));
    assert!(!c.publish(banks[2], 2 * BANK_BYTES, 1, true, &held[..1]));
    assert_eq!(c.states[banks[2]], RotorFSCacheFree as u8);
    conserved(c, &held);
    pool(c).give(&held);
    c.complete();
    invariant(c);
    let tabled = (BANKS - RANGE_BANKS + 1) * CELLS + cells(short);
    assert_eq!(pool(c).free(), SLOTS - tabled);
}

/// A drain frees every published bank's slots, a publication into a
/// draining cache returns its slots at once, and a reset returns the rest
/// and keeps the pool.
#[test]
fn a_draining_cache_returns_slots_at_once_and_a_reset_returns_the_rest() {
    let c = &mut pooled();
    fill(c, 0);
    let range = c.begin(
        1 << 30,
        RANGE_BYTES,
        RANGE_BYTES,
        RotorFSCacheExplicitDemand as u32,
    );
    let banks = reserve(c, RANGE_BANKS as u32);
    assert!(publish(
        c,
        banks[0] as usize,
        range.offset,
        BANK_BYTES as u32,
        false
    ));
    let held = take(c, CELLS);
    assert_eq!(pool(c).free(), SLOTS - (RANGE_BANKS + 2) * CELLS);
    c.drain();
    // Only the read's slots are out.
    assert_eq!(pool(c).free(), SLOTS - CELLS);
    conserved(c, &held);
    assert!(c.publish(
        banks[1] as usize,
        range.offset + BANK_BYTES,
        BANK_BYTES as u32,
        false,
        &held
    ));
    assert_eq!(c.held[banks[1] as usize], 0);
    assert!(c.idle());
    c.complete();
    c.reset();
    invariant(c);
    fill(c, 0);
    assert!(!c.idle());
    c.reset();
    assert!(c.idle() && c.pool.is_some());
    // A slot a read still holds is out of the pool: the lane is not idle
    // until it is back.
    let read = take(c, 1);
    assert!(!c.idle());
    pool(c).give(&read);
    assert!(c.idle());
    invariant(c);
}

/// A batch recycles a bank for each entry and hands each bank the slots its
/// entry's cells landed in, one for a page and one for each 64 KiB of a
/// longer entry; the banks keep them while the batch owns them and return
/// them when their file is retired.
#[test]
fn a_batch_entry_takes_its_cells_slots_and_retirement_returns_them() {
    let c = &mut pooled();
    for handle in 10..(10 + BANKS / RANGE_BANKS) as u64 {
        c.select(handle, 0, 0);
        fill(c, 0);
    }
    let count = TLShareReadBatchMaximum as usize;
    let banks = c.reserve_batch(count).unwrap();
    let banks = &banks[..count];
    assert_eq!(pool(c).free(), SPARE + count * CELLS);
    invariant(c);
    // A page, a cell and a byte, and a full message, then pages.
    let lengths = |index: usize| match index {
        1 => PAYLOAD as u32 + 1,
        2 => protocol::TLSharePayloadBytes as u32,
        _ => 4096,
    };
    let entries: Vec<_> = (0..count)
        .map(|index| protocol::ReadBatchEntry {
            handle: 40,
            offset: index as u64 * BANK_BYTES,
            length: lengths(index),
        })
        .collect();
    let total: usize = entries.iter().map(|entry| cells(entry.length)).sum();
    assert_eq!(total, count - 2 + 2 + 16);
    let held = take(c, total);
    conserved(c, &held);
    // A refused finish takes no slot: a slot too few or too many, entries
    // that are not the banks', and an entry no table holds.
    assert!(!c.finish_batch(&entries, banks, &held[..total - 1]));
    assert!(!c.finish_batch(&entries[..1], banks, &held[..1]));
    assert!(!c.finish_batch(&entries[..1], &banks[..1], &held[..2]));
    let mut long = entries.clone();
    long[0].length = BANK_BYTES as u32 + 1;
    let more = take(c, CELLS);
    let all: Vec<u16> = held.iter().chain(&more).copied().collect();
    assert!(!c.finish_batch(&long, banks, &all));
    pool(c).give(&more);
    conserved(c, &held);
    assert!(c.finish_batch(&entries, banks, &held));
    // Each bank's table is its entry's run of the batch's slots, in order.
    let mut first = 0;
    for (bank, entry) in banks.iter().zip(&entries) {
        let (bank, run) = (*bank as usize, cells(entry.length));
        assert_eq!(c.held[bank] as usize, run);
        assert_eq!(c.tables[bank][..run], held[first..first + run]);
        first += run;
    }
    assert_eq!(pool(c).free(), SPARE + count * CELLS - total);
    invariant(c);
    assert!(!c.retire_handle(40));
    assert_eq!(pool(c).free(), SPARE + count * CELLS - total);
    c.release_batch(banks);
    assert!(!c.retire_handle(40));
    assert_eq!(pool(c).free(), SPARE + count * CELLS);
    invariant(c);
}

/// A restart drops the pool with the slots a failed batch never returned.
/// The cache keeps one pool for a slab, and a slab that appears without a
/// restart starts full, with nothing published.
#[test]
fn a_restart_drops_the_pool_and_another_slab_starts_full() {
    let c = &mut pooled();
    fill(c, 0);
    assert!(c.reserve_batch(2).is_some());
    let lost = take(c, 2);
    conserved(c, &lost);
    let old = pool(c);
    c.restart();
    assert!(c.pool.is_none() && c.idle());
    invariant(c);
    assert_eq!(old.free(), SLOTS - 2);
    static NEXT: [u8; 2 * SLOTS] = [0; 2 * SLOTS];
    let slab = NEXT.as_ptr().cast_mut();
    let next = c.pool(slab, SLOTS, 1).unwrap();
    assert_eq!(next.free(), SLOTS);
    assert!(Arc::ptr_eq(&next, &c.pool(slab, SLOTS, 1).unwrap()));
    // A slab that cannot hold the cache's slots has no pool, and the cache
    // keeps the one it has.
    assert!(c.pool(slab, SLOTS - 1, 1).is_none());
    assert!(c.pool(ptr::null_mut(), SLOTS, 1).is_none());
    assert!(Arc::ptr_eq(&next, &c.pool(slab, SLOTS, 1).unwrap()));
    fill(c, 0);
    let range = c.begin(
        1 << 30,
        RANGE_BYTES,
        BANK_BYTES,
        RotorFSCacheExplicitDemand as u32,
    );
    assert_eq!(range.length, BANK_BYTES);
    assert!(c.contains(0));
    // The same address at another length is another slab.
    let other = c.pool(slab, 2 * SLOTS, 1).unwrap();
    assert!(!Arc::ptr_eq(&next, &other));
    assert_eq!(other.free(), SLOTS);
    assert!(!c.contains(0) && c.in_flight);
    invariant(c);
    // The range in flight keeps its reservation and publishes into it.
    let bank = reserve(c, 1)[0] as usize;
    assert!(publish(c, bank, RANGE_BYTES, BANK_BYTES as u32, false));
    c.complete();
    assert!(c.contains(RANGE_BYTES));
    invariant(c);
}

/// The byte of file `handle` at `position`.
fn byte(handle: u64, position: u64) -> u8 {
    (position.wrapping_mul(31) ^ (position >> 8) ^ handle.wrapping_mul(7)) as u8
}
/// Lands the cells of `length` bytes of file `handle` from `offset` in
/// `slots`, a payload each, as a lane's receives do: each cell's header,
/// sealed as its sender seals it, names its payload's length.
fn land(slab: &mut [u8], slots: &[u16], handle: u64, offset: u64, length: u32) {
    let payload = PAYLOAD as usize;
    let header = HEADER;
    for (index, slot) in slots.iter().enumerate() {
        let start = *slot as usize * SLOT;
        let first = index * payload;
        let count = (length as usize - first).min(payload);
        let sealed = cell::Header {
            kind: protocol::TLShareCellKindData,
            channel: 7,
            request: 99,
            sequence: index as u64,
            offset: offset + first as u64,
            payload: count as u32,
            ..cell::Header::default()
        };
        let place: &mut [u8; HEADER] = (&mut slab[start..start + header]).try_into().unwrap();
        sealed.seal(index as u32 + 1, place, crate::crc::checksum);
        for (at, value) in slab[start + header..][..count].iter_mut().enumerate() {
            *value = byte(handle, offset + (first + at) as u64);
        }
    }
}
/// Whether a copy of `length` bytes from `offset` of the selected file,
/// through the bank that holds them, gives the file's bytes.
fn copies(c: &mut Cache, slab: &[u8], offset: u64, length: usize) -> bool {
    let (status, view) = c.prepare(offset, true);
    assert_eq!(status, RotorFSCacheHit as u32);
    let mut output = vec![0xa5; length];
    // SAFETY: the view's bank is pinned and initialized; the output is a
    // distinct allocation of `length` bytes.
    assert!(unsafe {
        copy_bytes(
            &view.unwrap(),
            None,
            slab.as_ptr(),
            slab.len(),
            SLOT as u32,
            offset,
            output.as_mut_ptr(),
            length,
        )
    });
    (0..length).all(|at| output[at] == byte(c.handle, offset + at as u64))
}

/// A copy reads a bank through its table: the slots a pool handed out in
/// any order, entered in the order of the bank's data.
#[test]
fn a_copy_follows_its_banks_table() {
    let slot = SLOT;
    let payload = PAYLOAD;
    let mut slab = vec![0_u8; SLOTS * slot];
    let c = &mut Cache::default();
    let pool = c.pool(slab.as_mut_ptr(), slab.len(), slot as u32).unwrap();
    // The pool hands its slots out in an order of its own: 5 is coprime to
    // their count.
    let order: Vec<u16> = take(c, SLOTS)
        .iter()
        .map(|slot| ((*slot as usize + 1) * 5 % SLOTS) as u16)
        .collect();
    pool.give(&order);
    let length = (BANK_BYTES - 1000) as u32;
    c.select(7, 39, 0);
    let range = c.begin(1 << 30, 39, length as u64, RotorFSCacheDemand as u32);
    assert_eq!((range.offset, range.length), (39, length as u64));
    let bank = reserve(c, 1)[0] as usize;
    let slots = take(c, CELLS);
    assert_eq!(slots, order[..CELLS]);
    assert!(slots.windows(2).all(|pair| pair[1] != pair[0] + 1));
    land(&mut slab, &slots, 7, 39, length);
    assert!(c.publish(bank, 39, length, false, &slots));
    c.complete();
    invariant(c);
    assert_eq!(c.prepare(39, true).1.unwrap().slots[..], slots[..]);
    assert!(copies(c, &slab, 39, length as usize));
    // Across the first payload's end, and the last bytes alone.
    assert!(copies(c, &slab, 39 + payload - 7, 23));
    assert!(copies(c, &slab, 39 + length as u64 - 5, 5));
    // The file is retired and another takes its slots, entered the other
    // way round: the table's order is the data's, not the pool's.
    assert!(!c.retire_handle(7));
    assert!(c.idle());
    c.select(8, 0, 0);
    let range = c.begin(1 << 30, 0, length as u64, RotorFSCacheDemand as u32);
    assert_eq!(range.length, length as u64);
    let bank = reserve(c, 1)[0] as usize;
    let mut slots = take(c, CELLS);
    slots.reverse();
    land(&mut slab, &slots, 8, 0, length);
    assert!(c.publish(bank, 0, length, false, &slots));
    c.complete();
    invariant(c);
    assert!(copies(c, &slab, 0, length as usize));
    assert!(copies(c, &slab, payload - 7, 23));
    // A view that names a slot past the slab is refused before any copy.
    let mut view = c.prepare(0, true).1.unwrap();
    view.slots[CELLS - 1] = SLOTS as u16;
    let mut output = [0xa5_u8; 4];
    // SAFETY: live slab and a distinct output; the view must be refused.
    assert!(!unsafe {
        copy_bytes(
            &view,
            None,
            slab.as_ptr(),
            slab.len(),
            slot as u32,
            0,
            output.as_mut_ptr(),
            1,
        )
    });
    assert_eq!(output, [0xa5; 4]);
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

#[test]
fn handle_set_handles_inline_and_overflow_without_duplicates() {
    let mut set = HandleSet::default();
    for handle in 1..=12_u64 {
        set.insert(handle);
        set.insert(handle);
    }
    assert_eq!(set.len(), 12);
    for handle in 1..=12_u64 {
        assert!(set.contains(handle));
    }
    assert!(!set.contains(99));
}

#[test]
fn producing_covers_tracks_active_stream_range_only() {
    let c = &mut pooled();
    c.select(10, 0, RANGE_BYTES);
    assert!(!c.producing_covers(10, 0, 1));
    let range = c.begin(1 << 30, 64 << 20, RANGE_BYTES, RotorFSCacheDemand as u32);
    assert_eq!((range.offset, range.length), (64 << 20, RANGE_BYTES));
    assert!(c.producing_covers(10, 64 << 20, 1 << 20));
    assert!(c.producing_covers(10, (64 << 20) + RANGE_BYTES - 1, 1));
    assert!(!c.producing_covers(10, (64 << 20) - 1, 2));
    assert!(!c.producing_covers(10, (64 << 20) + RANGE_BYTES, 1));
    assert!(!c.producing_covers(20, 64 << 20, 1 << 20));
    c.complete();
    assert!(!c.producing_covers(10, 64 << 20, 1 << 20));
}

#[test]
fn pre_resolved_bank_copies_through_link_slab_without_re_reading_region_table() {
    use crate::cells::port::Port;
    use crate::region::{self, Region};
    use std::ffi::CString;

    let name = CString::new(format!("/rfs-cr-{}", std::process::id())).unwrap();
    let _ = region::unlink(&name);
    let agent = Region::create(&name, 64, SLOT).unwrap();
    let mut port = Port::map(&name, agent.bytes()).unwrap();
    let _ = region::unlink(&name);
    agent.set_channel(7);
    agent.set_state(region::TLRegionStateAttached, 0);

    let link = crate::slab::Slab::create(64 * SLOT).unwrap();
    let (_let_go, held) = crate::link_client::pipe().unwrap();
    port.take_slab(link.descriptor().try_clone_to_owned().unwrap(), held)
        .unwrap();

    // Open a READ through the port so the Agent obtains validated region slots.
    let length = (BANK_BYTES - 1000) as u32;
    let region_slots: [u16; CELLS] = std::array::from_fn(|i| (i + 5) as u16);
    let request = cell::Request {
        operation: protocol::TLShareCellOperationRead,
        handle: 7,
        offset: 39,
        length: u64::from(length),
        ..cell::Request::default()
    };
    let _seat = port.open(1, &request, &region_slots, &|| 0).unwrap();
    let open = agent.pop().unwrap().unwrap();
    let decoded = agent.request(open.seat as usize).unwrap();
    let landing = agent.landing(open.seat as usize, &decoded, open.a).unwrap();

    // Land cells into reverse-ordered link-slab slots so cell[0] has a higher
    // address than cell[CELLS - 1], exercising min_ptr offset calculation.
    let link_slots: [u16; CELLS] = std::array::from_fn(|i| (63 - i) as u16);
    // SAFETY: exclusive ownership of the test link slab mapping.
    let link_bytes = unsafe { slice::from_raw_parts_mut(link.base().cast::<u8>(), link.bytes()) };
    land(link_bytes, &link_slots, 7, 39, length);
    for (slot, &link_slot) in landing.iter().zip(&link_slots) {
        agent.hand(*slot, link_slot);
    }

    let resolved = resolve_bank(Some(&port), &region_slots, length).expect("resolved bank");
    let c = &mut pooled();
    c.select(7, 39, 0);
    let _ = c.begin(1 << 30, 39, u64::from(length), RotorFSCacheDemand as u32);
    let bank = reserve(c, 1)[0] as usize;
    let pool_slots = take(c, CELLS);
    assert!(c.publish_resolved(bank, 39, length, false, &pool_slots, Some(resolved)));
    c.complete();

    let (status, view) = c.prepare(39, true);
    assert_eq!(status, RotorFSCacheHit as u32);
    let view = view.unwrap();
    assert!(!view.base.is_null());

    // Overwrite region handover table to prove copy_bytes does NOT re-read it.
    for slot in landing.iter() {
        agent.hand(*slot, 0);
    }

    // Copy across a cell boundary and the partial final cell, passing null slab
    // to prove the fast path uses the pre-resolved link base directly.
    for (at, len) in [
        (39, length as usize),
        (39 + PAYLOAD - 7, 23),
        (39 + u64::from(length) - 5, 5),
    ] {
        let mut output = vec![0xa5; len];
        // SAFETY: pinned resolved view backed by live `port`; distinct output.
        assert!(unsafe {
            copy_bytes(
                &view,
                Some(&port),
                ptr::null(),
                0,
                0,
                at,
                output.as_mut_ptr(),
                len,
            )
        });
        assert!((0..len).all(|i| output[i] == byte(7, at + i as u64)));
    }
    // Without a live port, a resolved view is refused.
    let mut output = [0xa5; 4];
    // SAFETY: distinct output; must reject missing port before reading memory.
    assert!(!unsafe { copy_bytes(&view, None, ptr::null(), 0, 0, 39, output.as_mut_ptr(), 4,) });
    assert_eq!(output, [0xa5; 4]);

    // Corrupting a cell header makes resolve_bank return None (fallback path).
    for (slot, &link_slot) in landing.iter().zip(&link_slots) {
        agent.hand(*slot, link_slot);
    }
    let bad = link_slots[0] as usize * SLOT;
    link_bytes[bad + 40..bad + 44].copy_from_slice(&0_u32.to_be_bytes());
    assert!(resolve_bank(Some(&port), &region_slots, length).is_none());

    // Retiring the handle vacates the bank and clears its resolved pointer.
    assert!(!c.retire_handle(7));
    assert!(c.resolved_base[bank].is_null());
}

#[test]
fn staged_stream_range_reserves_promotes_and_aborts_cleanly() {
    let c = &mut pooled();
    let file_size = 128 << 20;
    c.select(10, 0, 2 * RANGE_BYTES);
    // Start active range [24..48 MiB) while consumer has progressed to 12 MiB.
    let active = c.begin(
        file_size,
        RANGE_BYTES,
        RANGE_BYTES,
        RotorFSCacheExplicitPrefetch as u32,
    );
    assert_eq!((active.offset, active.length), (RANGE_BYTES, RANGE_BYTES));
    let active_banks = reserve(c, RANGE_BANKS as u32);
    // Without forward consumption past the half-window threshold, begin_staged stays idle.
    assert!(c.begin_staged(file_size).is_none());
    c.select(10, RANGE_BYTES / 2, 2 * RANGE_BYTES);
    assert!(c.begin_staged(file_size).is_none());
    // Advance high_water to 24 MiB: desired = high_water + 48 MiB - 48 MiB = 24 MiB.
    c.select(10, RANGE_BYTES, 2 * RANGE_BYTES);
    let (staged, staged_banks, count) = c.begin_staged(file_size).expect("staged successor");
    assert_eq!(
        (staged.handle, staged.offset, staged.length, count),
        (10, 2 * RANGE_BYTES, RANGE_BYTES, RANGE_BANKS)
    );
    assert!(
        staged_banks[..count]
            .iter()
            .all(|b| !active_banks.contains(b))
    );
    assert!(c.producing_covers(10, 2 * RANGE_BYTES, 1 << 20));
    assert!(c.retire_handle(10));
    // Re-enable ahead after retire_handle zeroed it to exercise abort_staged.
    c.abort_staged();
    assert!(!c.producing_covers(10, 2 * RANGE_BYTES, 1 << 20));
    invariant(c);

    // EOF at stream_end prevents staging past the end of the file.
    c.select(10, RANGE_BYTES, 2 * RANGE_BYTES);
    assert!(c.begin_staged(2 * RANGE_BYTES).is_none());
    let (staged, staged_banks, count) = c.begin_staged(file_size).expect("staged again");
    assert_eq!(count, RANGE_BANKS);
    for (i, &bank) in active_banks.iter().enumerate() {
        assert!(publish(
            c,
            bank as usize,
            RANGE_BYTES + i as u64 * BANK_BYTES,
            BANK_BYTES as u32,
            false
        ));
    }
    // Truncating the file below staged_end declines promotion cleanly.
    assert!(c.promote_staged(2 * RANGE_BYTES).is_none());
    let promoted = c.promote_staged(file_size).expect("promoted");
    assert_eq!(
        (promoted.handle, promoted.offset, promoted.length),
        (staged.handle, staged.offset, staged.length)
    );
    invariant(c);
    // Publish promoted banks and complete.
    for (i, &bank) in staged_banks[..count].iter().enumerate() {
        assert!(publish(
            c,
            bank as usize,
            2 * RANGE_BYTES + i as u64 * BANK_BYTES,
            BANK_BYTES as u32,
            false
        ));
    }
    c.complete();
    invariant(c);
    assert!(c.covers_file(10, RANGE_BYTES, (2 * RANGE_BYTES) as usize));
}

#[test]
fn staged_stream_range_allows_in_range_waiters_and_declines_seeks() {
    let c = &mut pooled();
    let file_size = 128 << 20;
    c.select(10, RANGE_BYTES, 2 * RANGE_BYTES);
    let active = c.begin(
        file_size,
        RANGE_BYTES,
        RANGE_BYTES,
        RotorFSCacheExplicitPrefetch as u32,
    );
    assert_eq!((active.offset, active.length), (RANGE_BYTES, RANGE_BYTES));
    let active_banks = reserve(c, RANGE_BANKS as u32);

    // Case 1: foreground reader misses on a backward or far-forward seek
    // outside `[stream_offset, staged_end)` -> begin_staged declines.
    assert_eq!(c.prepare(0, true).0, RotorFSCacheWait as u32);
    assert!(c.begin_staged(file_size).is_none());
    assert_eq!(c.prepare(4 * RANGE_BYTES, true).0, RotorFSCacheWait as u32);
    assert!(c.begin_staged(file_size).is_none());

    // Case 2: foreground reader catches up to the wire and misses on Bank 6
    // (`stream_offset + 6 * BANK_BYTES`) -> begin_staged succeeds!
    let bank6_offset = RANGE_BYTES + 6 * BANK_BYTES;
    assert_eq!(c.prepare(bank6_offset, true).0, RotorFSCacheWait as u32);
    let (staged, staged_banks, count) = c
        .begin_staged(file_size)
        .expect("stage while waiting on active bank");
    assert_eq!(
        (staged.offset, staged.length, count),
        (2 * RANGE_BYTES, RANGE_BYTES, RANGE_BANKS)
    );

    // Publish all banks of the active range including Bank 7 while `waiting`
    // is still true (waiter missed on Bank 7 right before it published and has
    // not yet woken to clear `waiting`).
    let bank7_offset = RANGE_BYTES + 7 * BANK_BYTES;
    assert_eq!(c.prepare(bank7_offset, true).0, RotorFSCacheWait as u32);
    for (i, &bank) in active_banks.iter().enumerate() {
        assert!(publish(
            c,
            bank as usize,
            RANGE_BYTES + i as u64 * BANK_BYTES,
            BANK_BYTES as u32,
            false
        ));
    }
    // Seek outside `[staged_offset, staged_end)` (and not in cache) declines
    // promotion cleanly.
    assert_eq!(c.prepare(4 * RANGE_BYTES, true).0, RotorFSCacheWait as u32);
    assert!(c.promote_staged(file_size).is_none());
    assert_eq!(c.prepare(0, true).0, RotorFSCacheWait as u32);
    assert!(c.promote_staged(file_size).is_none());

    // Waiter on published Bank 7 (still marked `waiting`) allows promotion!
    c.waiting = true;
    c.waiting_handle = 10;
    c.waiting_offset = bank7_offset;
    let promoted = c
        .promote_staged(file_size)
        .expect("promote while waiter on published Bank 7 still wakes");
    assert_eq!(
        (promoted.offset, promoted.length),
        (2 * RANGE_BYTES, RANGE_BYTES)
    );
    invariant(c);

    // Now test Case 3: waiter missed directly on `staged_offset` (`3 * RANGE_BYTES`)
    // before the active range finished -> both `begin_staged` and `promote_staged`
    // allow it!
    c.select(10, 2 * RANGE_BYTES, 2 * RANGE_BYTES);
    let next_staged_offset = 3 * RANGE_BYTES;
    assert_eq!(
        c.prepare(next_staged_offset, true).0,
        RotorFSCacheWait as u32
    );
    let (staged2, staged2_banks, count2) = c
        .begin_staged(file_size)
        .expect("stage while waiting directly on staged_offset");
    assert_eq!(
        (staged2.offset, staged2.length),
        (next_staged_offset, RANGE_BYTES)
    );
    for (i, &bank) in staged_banks[..count].iter().enumerate() {
        assert!(publish(
            c,
            bank as usize,
            2 * RANGE_BYTES + i as u64 * BANK_BYTES,
            BANK_BYTES as u32,
            false
        ));
    }
    // `waiting` is still true at `next_staged_offset`: promotion succeeds!
    let promoted2 = c
        .promote_staged(file_size)
        .expect("promote while waiting directly on staged_offset");
    assert_eq!(
        (promoted2.offset, promoted2.length),
        (next_staged_offset, RANGE_BYTES)
    );
    for (i, &bank) in staged2_banks[..count2].iter().enumerate() {
        assert!(publish(
            c,
            bank as usize,
            next_staged_offset + i as u64 * BANK_BYTES,
            BANK_BYTES as u32,
            false
        ));
    }
    c.complete();
    invariant(c);
}

#[test]
fn steady_state_72_mib_stream_stages_full_successor_with_24_mib_buffered() {
    let c = &mut pooled();
    let file_size = 256 << 20;
    c.select(10, 0, 3 * RANGE_BYTES);
    assert_eq!(c.ahead, 3 * RANGE_BYTES);
    // Cache holds [0..24 MiB) (consumed history) and [24..48 MiB) (full 24 MiB
    // unread read-ahead ahead of high_water = 24 MiB).
    let consumed_range = stream(c, 0, RotorFSCacheExplicitPrefetch);
    let buffered_range = stream(c, RANGE_BYTES, RotorFSCacheExplicitPrefetch);
    // Start active range READ #N = [48..72 MiB).
    let active = c.begin(
        file_size,
        2 * RANGE_BYTES,
        RANGE_BYTES,
        RotorFSCacheExplicitPrefetch as u32,
    );
    assert_eq!(
        (active.offset, active.length),
        (2 * RANGE_BYTES, RANGE_BYTES)
    );
    let active_banks = reserve(c, RANGE_BANKS as u32);

    // 1 byte short of `stream_offset - 24 MiB`: desired = 24 MiB - 1 < 24 MiB.
    c.select(10, RANGE_BYTES - 1, 3 * RANGE_BYTES);
    assert!(c.begin_staged(file_size).is_none());

    // Steady state: high_water == stream_offset - 24 MiB (a full 24 MiB range
    // buffered ahead of high_water) -> desired == 24 MiB -> stages full 24 MiB
    // successor [72..96 MiB)!
    c.select(10, RANGE_BYTES, 3 * RANGE_BYTES);
    let (staged, staged_banks, count) = c
        .begin_staged(file_size)
        .expect("full 24 MiB successor with 24 MiB buffered ahead of high_water");
    assert_eq!(
        (staged.handle, staged.offset, staged.length, count),
        (10, 3 * RANGE_BYTES, RANGE_BYTES, RANGE_BANKS)
    );
    // Buffered unread banks [24..48 MiB) and active banks [48..72 MiB) stay intact.
    assert!(
        staged_banks[..count]
            .iter()
            .all(|b| !buffered_range.contains(b) && !active_banks.contains(b))
    );
    assert!(c.covers_file(10, RANGE_BYTES, RANGE_BYTES as usize));
    assert!(!consumed_range.is_empty());
    invariant(c);

    // Publish active [48..72 MiB), promote staged [72..96 MiB), publish and complete.
    for (i, &bank) in active_banks.iter().enumerate() {
        assert!(publish(
            c,
            bank as usize,
            2 * RANGE_BYTES + i as u64 * BANK_BYTES,
            BANK_BYTES as u32,
            false
        ));
    }
    let promoted = c.promote_staged(file_size).expect("promoted");
    assert_eq!(
        (promoted.offset, promoted.length),
        (3 * RANGE_BYTES, RANGE_BYTES)
    );
    for (i, &bank) in staged_banks[..count].iter().enumerate() {
        assert!(publish(
            c,
            bank as usize,
            3 * RANGE_BYTES + i as u64 * BANK_BYTES,
            BANK_BYTES as u32,
            false
        ));
    }
    c.complete();
    invariant(c);
    assert!(c.covers_file(10, RANGE_BYTES, (3 * RANGE_BYTES) as usize));
}

#[test]
fn seventy_two_mib_stream_protects_future_banks_in_begin_and_begin_staged() {
    const MIB: u64 = 1 << 20;
    // Part 1: Cache::begin() never evicts unread 48..72 MiB future banks of a
    // 72 MiB stream (including a bank straddling 72 MiB - 1), while banks
    // starting >= 72 MiB ahead remain reusable and shrinking ahead to 48 MiB
    // releases 48..72 MiB again.
    let c = &mut pooled();
    c.select(10, 0, 3 * RANGE_BYTES);
    for i in 0..BANKS {
        let offset = if i < 24 {
            i as u64 * MIB
        } else if i == BANKS - 1 {
            72 * MIB - 1
        } else {
            (48 + (i as u64 - 24)) * MIB
        };
        let bytes = if i == BANKS - 1 { 2 } else { 1 };
        let r = c.begin(256 * MIB, offset, bytes, RotorFSCacheExplicitDemand as u32);
        assert_eq!(r.length, bytes);
        let banks = reserve(c, 1);
        assert!(publish(c, banks[0] as usize, offset, bytes as u32, false));
        c.complete();
    }
    c.select(10, 0, 3 * RANGE_BYTES);
    // Every bank starts below 72 MiB: prefetch must not evict any 48..72 MiB bank.
    let refused = c.begin(
        256 * MIB,
        24 * MIB,
        RANGE_BYTES,
        RotorFSCacheExplicitPrefetch as u32,
    );
    assert_eq!(refused.length, 0);
    assert!(!c.in_flight);
    assert!(c.contains(48 * MIB) && c.contains(72 * MIB - 1));
    invariant(c);

    // If the stream shrinks back to 48 MiB (e.g. 3 sharers), 48..72 MiB banks
    // become reusable again.
    c.select(10, 0, 2 * RANGE_BYTES);
    let shrunk = c.begin(
        256 * MIB,
        24 * MIB,
        BANK_BYTES,
        RotorFSCacheExplicitPrefetch as u32,
    );
    assert_eq!(shrunk.length, BANK_BYTES);
    c.complete();
    invariant(c);

    // Part 2: Cache::begin_staged() also protects 48..72 MiB future banks of a
    // 72 MiB stream while reclaiming banks starting >= 72 MiB ahead.
    let c = &mut pooled();
    c.select(10, 0, 3 * RANGE_BYTES);
    // 32 banks inside [0..24 MiB) + 8 banks inside [60..68 MiB) (which lie in
    // [48..72 MiB) ahead of high_water = 0). Remaining 8 banks host the active
    // stream [24..48 MiB).
    for i in 0..32u64 {
        let offset = i * 512 * 1024;
        let r = c.begin(256 * MIB, offset, 1, RotorFSCacheExplicitDemand as u32);
        assert_eq!(r.length, 1);
        let banks = reserve(c, 1);
        assert!(publish(c, banks[0] as usize, offset, 1, false));
        c.complete();
    }
    for i in 0..8u64 {
        let offset = (60 + i) * MIB;
        let r = c.begin(256 * MIB, offset, 1, RotorFSCacheExplicitDemand as u32);
        assert_eq!(r.length, 1);
        let banks = reserve(c, 1);
        assert!(publish(c, banks[0] as usize, offset, 1, false));
        c.complete();
    }
    c.select(10, 0, 3 * RANGE_BYTES);
    let active = c.begin(
        256 * MIB,
        RANGE_BYTES,
        RANGE_BYTES,
        RotorFSCacheExplicitPrefetch as u32,
    );
    assert_eq!((active.offset, active.length), (RANGE_BYTES, RANGE_BYTES));
    let _active_banks = reserve(c, RANGE_BANKS as u32);
    // `offset = 48 MiB`, `desired = 24 MiB`, clamped at cached `60 MiB` -> 12 MiB
    // (4 banks needed). All 40 ready banks lie in [0..72 MiB), so begin_staged
    // must decline rather than evicting the [60..68 MiB) future banks!
    assert!(c.begin_staged(256 * MIB).is_none());
    for i in 0..8u64 {
        assert!(
            c.contains((60 + i) * MIB),
            "future bank {} preserved",
            60 + i
        );
    }
    c.complete();
    invariant(c);

    // With 28 banks in [0..24 MiB), 8 banks in [60..68 MiB), and 4 banks at
    // [72..76 MiB) (>= 72 MiB ahead of high_water = 0), active takes the 8 free
    // banks and begin_staged reclaims ONLY [72..76 MiB), preserving [60..68 MiB).
    let c = &mut pooled();
    c.select(10, 0, 3 * RANGE_BYTES);
    for i in 0..28u64 {
        let offset = i * 512 * 1024;
        let r = c.begin(256 * MIB, offset, 1, RotorFSCacheExplicitDemand as u32);
        assert_eq!(r.length, 1);
        let banks = reserve(c, 1);
        assert!(publish(c, banks[0] as usize, offset, 1, false));
        c.complete();
    }
    for i in 0..8u64 {
        let offset = (60 + i) * MIB;
        let r = c.begin(256 * MIB, offset, 1, RotorFSCacheExplicitDemand as u32);
        assert_eq!(r.length, 1);
        let banks = reserve(c, 1);
        assert!(publish(c, banks[0] as usize, offset, 1, false));
        c.complete();
    }
    for i in 0..4u64 {
        let offset = (72 + i) * MIB;
        let r = c.begin(256 * MIB, offset, 1, RotorFSCacheExplicitDemand as u32);
        assert_eq!(r.length, 1);
        let banks = reserve(c, 1);
        assert!(publish(c, banks[0] as usize, offset, 1, false));
        c.complete();
    }
    c.select(10, 0, 3 * RANGE_BYTES);
    let active = c.begin(
        256 * MIB,
        RANGE_BYTES,
        RANGE_BYTES,
        RotorFSCacheExplicitPrefetch as u32,
    );
    assert_eq!((active.offset, active.length), (RANGE_BYTES, RANGE_BYTES));
    let _active_banks = reserve(c, RANGE_BANKS as u32);
    let (staged, _, count) = c
        .begin_staged(256 * MIB)
        .expect("reclaims >= 72 MiB banks without touching 60..68 MiB");
    assert_eq!(
        (staged.offset, staged.length, count),
        (48 * MIB, 12 * MIB, 4)
    );
    for i in 0..8u64 {
        assert!(
            c.contains((60 + i) * MIB),
            "future bank {} preserved",
            60 + i
        );
    }
    for i in 0..4u64 {
        assert!(
            !c.contains((72 + i) * MIB),
            "distant bank {} reclaimed",
            72 + i
        );
    }
    c.complete();
    invariant(c);
}

#[test]
fn multi_file_fairness_preserves_unread_windows_at_72_and_48_mib() {
    let file_size = 256 << 20;

    // 1. Two sharers: pool_share(2) == 72 MiB (24 banks each = 48 banks total).
    // File 20 holds 72 MiB of unread read-ahead; file 10 holds [0..24 MiB)
    // consumed, [24..48 MiB) unread, and active [48..72 MiB). Staging file 10's
    // successor [72..96 MiB) recycles ONLY file 10's own [0..24 MiB) history
    // and never touches file 20's unread read-ahead.
    let c = &mut pooled();
    assert_eq!(pool_share(2), 3 * RANGE_BYTES);
    c.select(20, 0, pool_share(2));
    for pass in 0..3u64 {
        stream(c, pass * RANGE_BYTES, RotorFSCacheExplicitPrefetch);
    }
    c.select(10, 0, pool_share(2));
    let f10_old = stream(c, 0, RotorFSCacheExplicitPrefetch);
    let f10_unread = stream(c, RANGE_BYTES, RotorFSCacheExplicitPrefetch);
    let mut owners = HandleSet::default();
    c.window_owners(10, &mut owners);
    assert_eq!(owners.len(), 1);
    assert!(owners.contains(20));

    let active = c.begin(
        file_size,
        2 * RANGE_BYTES,
        RANGE_BYTES,
        RotorFSCacheExplicitPrefetch as u32,
    );
    assert_eq!(
        (active.offset, active.length),
        (2 * RANGE_BYTES, RANGE_BYTES)
    );
    let _active_banks = reserve(c, RANGE_BANKS as u32);
    c.select(10, RANGE_BYTES, pool_share(2));
    let (staged, staged_banks, count) = c
        .begin_staged(file_size)
        .expect("two-sharer 72 MiB staging recycles own history");
    assert_eq!(
        (staged.offset, staged.length, count),
        (3 * RANGE_BYTES, RANGE_BYTES, RANGE_BANKS)
    );
    assert!(staged_banks[..count].iter().all(|b| f10_old.contains(b)));
    assert!(
        staged_banks[..count]
            .iter()
            .all(|b| !f10_unread.contains(b))
    );
    assert!(c.covers_file(20, 0, (3 * RANGE_BYTES) as usize));
    assert!(c.covers_file(10, RANGE_BYTES, RANGE_BYTES as usize));
    c.complete();
    invariant(c);

    // 2. Three sharers: pool_share(3) == 48 MiB (16 banks each = 48 banks total).
    // Files 20 and 30 each hold 48 MiB of unread read-ahead (32 banks total);
    // file 10 fills its 48 MiB share (16 banks), consumes [0..24 MiB), and
    // refills [48..72 MiB) using ONLY its own consumed history, while a fourth
    // file's prefetch evicts none of the three unread windows.
    let c = &mut pooled();
    assert_eq!(pool_share(3), 2 * RANGE_BYTES);
    for handle in [20u64, 30u64] {
        c.select(handle, 0, pool_share(3));
        stream(c, 0, RotorFSCacheExplicitPrefetch);
        stream(c, RANGE_BYTES, RotorFSCacheExplicitPrefetch);
    }
    let mut owners = HandleSet::default();
    c.window_owners(10, &mut owners);
    assert_eq!(owners.len(), 2);
    assert!(owners.contains(20) && owners.contains(30));

    c.select(10, 0, pool_share(1 + owners.len()));
    assert_eq!(c.ahead, 2 * RANGE_BYTES);
    let f10_first = stream(c, 0, RotorFSCachePrefetch);
    let _f10_second = stream(c, RANGE_BYTES, RotorFSCachePrefetch);
    // Consume [0..24 MiB) of file 10.
    for (i, &bank) in f10_first.iter().enumerate() {
        let offset = i as u64 * BANK_BYTES;
        assert_eq!(pin(c, offset), bank);
        // SAFETY: exclusive fixture cache; current pin is this bank.
        unsafe {
            consumed(c, offset, BANK_BYTES as usize);
            read_progress(c, offset + BANK_BYTES);
        }
    }
    // Pin first bank of [24..48 MiB) so f10_first's last bank is unpinned.
    assert_eq!(c.prepare(RANGE_BYTES, true).0, RotorFSCacheHit as u32);
    let refill = stream(c, 2 * RANGE_BYTES, RotorFSCachePrefetch);
    assert_eq!(refill, f10_first);
    assert!(c.covers_file(20, 0, (2 * RANGE_BYTES) as usize));
    assert!(c.covers_file(30, 0, (2 * RANGE_BYTES) as usize));
    // A fourth file cannot evict any of the three streams' unread windows.
    c.select(40, 0, RANGE_BYTES);
    assert_eq!(
        c.begin(file_size, 0, 0, RotorFSCachePrefetch as u32).length,
        0
    );
    assert!(c.covers_file(10, RANGE_BYTES, (2 * RANGE_BYTES) as usize));
    assert!(c.covers_file(20, 0, (2 * RANGE_BYTES) as usize));
    assert!(c.covers_file(30, 0, (2 * RANGE_BYTES) as usize));
    invariant(c);
}

#[test]
fn resolved_aligned_fast_path_and_partial_trailing_cell_checks() {
    use crate::cells::port::Port;
    use crate::region::{self, Region};
    use std::ffi::CString;

    let name = CString::new(format!("/rfs-aligned-{}", std::process::id())).unwrap();
    let _ = region::unlink(&name);
    let agent = Region::create(&name, 64, SLOT).unwrap();
    let mut port = Port::map(&name, agent.bytes()).unwrap();
    let _ = region::unlink(&name);
    agent.set_channel(9);
    agent.set_state(region::TLRegionStateAttached, 0);

    let link = crate::slab::Slab::create(64 * SLOT).unwrap();
    let (_let_go, held) = crate::link_client::pipe().unwrap();
    port.take_slab(link.descriptor().try_clone_to_owned().unwrap(), held)
        .unwrap();

    // SAFETY: exclusive ownership of the test link slab mapping.
    let link_bytes = unsafe { slice::from_raw_parts_mut(link.base().cast::<u8>(), link.bytes()) };
    let mib = 1024 * 1024;
    let region_slots: [u16; CELLS] = std::array::from_fn(|i| (i + 3) as u16);
    let link_slots: [u16; CELLS] = std::array::from_fn(|i| ((i * 7 + 5) % 64) as u16);

    // Case 1: Full 3 MiB bank (48 full 64 KiB cells) exercises the aligned
    // constant-size 64 KiB loop, zero-length edge cases, and unaligned reads.
    let full_len = BANK_BYTES as u32;
    let full_request = cell::Request {
        operation: protocol::TLShareCellOperationRead,
        handle: 11,
        offset: 0,
        length: u64::from(full_len),
        ..cell::Request::default()
    };
    let _seat1 = port.open(1, &full_request, &region_slots, &|| 0).unwrap();
    let open1 = agent.pop().unwrap().unwrap();
    let decoded1 = agent.request(open1.seat as usize).unwrap();
    let landing1 = agent
        .landing(open1.seat as usize, &decoded1, open1.a)
        .unwrap();
    land(link_bytes, &link_slots, 11, 0, full_len);
    for (slot, &link_slot) in landing1.iter().zip(&link_slots) {
        agent.hand(*slot, link_slot);
    }

    let resolved = resolve_bank(Some(&port), &region_slots, full_len).expect("full resolved bank");
    let c = &mut pooled();
    c.select(11, 0, 0);
    let _ = c.begin(1 << 30, 0, u64::from(full_len), RotorFSCacheDemand as u32);
    let bank = reserve(c, 1)[0] as usize;
    let pool_slots = take(c, CELLS);
    assert!(c.publish_resolved(bank, 0, full_len, false, &pool_slots, Some(resolved)));
    c.complete();
    let view = c.prepare(0, true).1.unwrap();
    assert!(!view.base.is_null());

    // Aligned 1 MiB slices, full 3 MiB slice, and unaligned cross-cell slice.
    for (at, len) in [
        (0_u64, mib),
        (mib as u64, mib),
        (2 * mib as u64, mib),
        (0_u64, full_len as usize),
        (PAYLOAD - 7, PAYLOAD as usize + 23),
    ] {
        let mut output = vec![0x5a_u8; len];
        // SAFETY: pinned resolved view backed by live `port`; distinct output.
        assert!(unsafe {
            copy_bytes(
                &view,
                Some(&port),
                ptr::null(),
                0,
                0,
                at,
                output.as_mut_ptr(),
                len,
            )
        });
        assert!((0..len).all(|i| output[i] == byte(11, at + i as u64)));
    }
    // Zero-length copies at bank start and exact bank end succeed untouched.
    let mut guard = [0x5a_u8; 4];
    for at in [0_u64, BANK_BYTES] {
        // SAFETY: pinned resolved view; length is zero so guard is untouched.
        assert!(unsafe {
            copy_bytes(
                &view,
                Some(&port),
                ptr::null(),
                0,
                0,
                at,
                guard.as_mut_ptr(),
                0,
            )
        });
    }
    assert_eq!(guard, [0x5a; 4]);

    // Case 2: Partial trailing cell (`BANK_BYTES - 1000`). Aligned whole-cell
    // prefix uses the fast loop; corrupting the partial trailing cell's header
    // rejects reads touching it while leaving the full-cell prefix intact.
    let partial_len = (BANK_BYTES - 1000) as u32;
    let partial_request = cell::Request {
        operation: protocol::TLShareCellOperationRead,
        handle: 12,
        offset: 0,
        length: u64::from(partial_len),
        ..cell::Request::default()
    };
    let _seat2 = port
        .open(2, &partial_request, &region_slots, &|| 0)
        .unwrap();
    let open2 = agent.pop().unwrap().unwrap();
    let decoded2 = agent.request(open2.seat as usize).unwrap();
    let landing2 = agent
        .landing(open2.seat as usize, &decoded2, open2.a)
        .unwrap();
    land(link_bytes, &link_slots, 12, 0, partial_len);
    for (slot, &link_slot) in landing2.iter().zip(&link_slots) {
        agent.hand(*slot, link_slot);
    }

    let resolved_partial =
        resolve_bank(Some(&port), &region_slots, partial_len).expect("partial resolved bank");
    c.select(12, 0, 0);
    let _ = c.begin(
        1 << 30,
        0,
        u64::from(partial_len),
        RotorFSCacheDemand as u32,
    );
    let bank2 = reserve(c, 1)[0] as usize;
    let pool_slots2 = take(c, CELLS);
    assert!(c.publish_resolved(
        bank2,
        0,
        partial_len,
        false,
        &pool_slots2,
        Some(resolved_partial),
    ));
    c.complete();
    let view2 = c.prepare(0, true).1.unwrap();

    // Corrupt trailing cell's payloadBytes header after publication.
    let trailing_slot = link_slots[CELLS - 1] as usize * SLOT;
    let wrong_len = (PAYLOAD as u32 - 1001).to_be_bytes();
    link_bytes[trailing_slot + PAYLOAD_BYTES_AT..trailing_slot + PAYLOAD_BYTES_AT + 4]
        .copy_from_slice(&wrong_len);

    // Aligned 1 MiB prefix inside full cells still succeeds cleanly.
    let mut prefix = vec![0_u8; mib];
    // SAFETY: pinned resolved view backed by live `port`; distinct output.
    assert!(unsafe {
        copy_bytes(
            &view2,
            Some(&port),
            ptr::null(),
            0,
            0,
            0,
            prefix.as_mut_ptr(),
            mib,
        )
    });
    assert!((0..mib).all(|i| prefix[i] == byte(12, i as u64)));

    // Reading the corrupted trailing cell is rejected.
    let mut tail = [0xa5_u8; 16];
    // SAFETY: pinned resolved view backed by live `port`; distinct output.
    assert!(!unsafe {
        copy_bytes(
            &view2,
            Some(&port),
            ptr::null(),
            0,
            0,
            u64::from(partial_len) - 16,
            tail.as_mut_ptr(),
            16,
        )
    });
    assert_eq!(tail, [0xa5; 16]);
}

#[test]
fn copy_view_consumed_tracks_speculative_and_demand_frontiers() {
    let c = &mut pooled();
    let mib = 1024 * 1024;
    c.select(7, 0, RANGE_BYTES);

    // Non-speculative demand bank reports `consumed == u32::MAX`.
    let demand = c.begin(1 << 30, 0, BANK_BYTES, RotorFSCacheExplicitDemand as u32);
    assert_eq!(demand.length, BANK_BYTES);
    let demand_bank = reserve(c, 1)[0] as usize;
    assert!(publish(c, demand_bank, 0, BANK_BYTES as u32, false));
    c.complete();
    let view = c.prepare(0, true).1.unwrap();
    assert_eq!(view.consumed, u32::MAX);

    // Speculative prefetch bank tracks `consumed` relative to `view.offset`
    // and agrees with `cache::consumed` across contiguous entries.
    let prefetch = c.begin(
        1 << 30,
        BANK_BYTES,
        BANK_BYTES,
        RotorFSCacheExplicitPrefetch as u32,
    );
    assert_eq!((prefetch.offset, prefetch.length), (BANK_BYTES, BANK_BYTES));
    let pref_bank = reserve(c, 1)[0] as usize;
    assert!(publish(c, pref_bank, BANK_BYTES, BANK_BYTES as u32, false));
    c.complete();

    let view1 = c.prepare(BANK_BYTES, true).1.unwrap();
    assert_eq!(view1.consumed, 0);
    // SAFETY: bank is pinned in `c` and exclusively owned by this test.
    assert_eq!(unsafe { consumed(c, BANK_BYTES, mib) }, mib as u64);

    let view2 = c.prepare(BANK_BYTES + mib as u64, true).1.unwrap();
    assert_eq!(view2.consumed, mib as u32);
    // Simulate contiguous entry consumption from `view2.consumed` and compare
    // with `cache::consumed` over the combined span.
    let mut rel = view2.consumed;
    let mut sum = 0_u64;
    for step in 0..2_u64 {
        let entry_offset = BANK_BYTES + (1 + step) * mib as u64;
        let start_rel = (entry_offset - view2.offset) as u32;
        let end_rel = start_rel + mib as u32;
        let fresh = end_rel.saturating_sub(start_rel.max(rel));
        rel = rel.max(end_rel);
        sum += u64::from(fresh);
    }
    assert_eq!(sum, 2 * mib as u64);
    // SAFETY: bank is pinned in `c` and exclusively owned by this test.
    let actual = unsafe { consumed(c, BANK_BYTES + mib as u64, 2 * mib) };
    assert_eq!(actual, sum);

    let view3 = c.prepare(BANK_BYTES, true).1.unwrap();
    assert_eq!(view3.consumed, BANK_BYTES as u32);
    // SAFETY: bank is pinned in `c`; fully consumed bank credits zero.
    assert_eq!(unsafe { consumed(c, BANK_BYTES, BANK_BYTES as usize) }, 0);
    invariant(c);
}

#[test]
fn begin_short_circuits_when_in_flight_or_discard() {
    let c = &mut pooled();
    c.select(7, 0, RANGE_BYTES);
    let range = c.begin(1 << 30, 0, BANK_BYTES, RotorFSCacheExplicitDemand as u32);
    assert_eq!(range.length, BANK_BYTES);
    assert!(!c.can_begin());
    // While in flight, prefetch begin short-circuits immediately.
    assert_eq!(
        c.begin(1 << 30, 0, 0, RotorFSCachePrefetch as u32).length,
        0
    );
    let bank = reserve(c, 1)[0] as usize;
    assert!(publish(c, bank, 0, BANK_BYTES as u32, false));
    c.complete();
    assert!(c.can_begin());
    c.drain();
    assert!(!c.can_begin());
    assert_eq!(
        c.begin(1 << 30, 0, 0, RotorFSCachePrefetch as u32).length,
        0
    );
    invariant(c);
}
