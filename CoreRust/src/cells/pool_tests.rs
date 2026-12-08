//! The slot pool's free list and slab geometry.
use super::*;

const SLOT: usize = 64;
const SLOTS: u16 = 12;

#[test]
fn a_pool_needs_a_slab_that_holds_its_slots() {
    let mut slab = vec![0_u8; SLOT * SLOTS as usize];
    let bytes = slab.len();
    assert!(Pool::new(slab.as_mut_ptr(), bytes, SLOT, SLOTS).is_some());
    for (slab, bytes, slot, slots) in [
        (std::ptr::null_mut(), bytes, SLOT, SLOTS),
        (slab.as_mut_ptr(), bytes - 1, SLOT, SLOTS),
        (slab.as_mut_ptr(), bytes, SLOT + 1, SLOTS),
        (slab.as_mut_ptr(), bytes, SLOT, SLOTS + 1),
        (slab.as_mut_ptr(), bytes, 0, SLOTS),
        (slab.as_mut_ptr(), bytes, SLOT, 0),
        (slab.as_mut_ptr(), isize::MAX as usize, usize::MAX, 2),
        (slab.as_mut_ptr(), isize::MAX as usize + 1, SLOT, SLOTS),
    ] {
        assert!(Pool::new(slab, bytes, slot, slots).is_none());
    }
}

#[test]
fn a_take_is_all_or_none_and_a_slot_is_where_its_index_says() {
    let mut slab = vec![0_u8; SLOT * SLOTS as usize];
    let base = slab.as_mut_ptr();
    let pool = Pool::new(base, slab.len(), SLOT, SLOTS).unwrap();
    assert_eq!(pool.free(), SLOTS as usize);
    // A new pool hands its slots out in slab order.
    let mut first = [u16::MAX; 5];
    assert!(pool.take(&mut first));
    assert_eq!(first, [0, 1, 2, 3, 4]);
    for slot in first {
        assert_eq!(pool.at(slot), base.wrapping_add(slot as usize * SLOT));
    }
    // More than is free takes nothing and writes nothing.
    let mut many = [u16::MAX; SLOTS as usize - 4];
    assert!(!pool.take(&mut many));
    assert!(many.iter().all(|slot| *slot == u16::MAX));
    assert_eq!(pool.free(), SLOTS as usize - 5);
    let mut rest = [u16::MAX; SLOTS as usize - 5];
    assert!(pool.take(&mut rest));
    assert_eq!(rest, [5, 6, 7, 8, 9, 10, 11]);
    assert_eq!(pool.free(), 0);
    assert!(!pool.take(&mut [0]));
    assert!(pool.take(&mut []));
}

#[test]
fn given_slots_are_taken_again_in_the_order_given() {
    let mut slab = vec![0_u8; SLOT * SLOTS as usize];
    let pool = Pool::new(slab.as_mut_ptr(), slab.len(), SLOT, SLOTS).unwrap();
    let mut all = [0; SLOTS as usize];
    assert!(pool.take(&mut all));
    pool.give(&[7, 2, 9]);
    pool.give(&[]);
    pool.give(&[4]);
    assert_eq!(pool.free(), 4);
    // The latest gift first, each in its own order.
    let mut again = [0; 4];
    assert!(pool.take(&mut again));
    assert_eq!(again, [4, 7, 2, 9]);
    assert_eq!(pool.free(), 0);
}

#[test]
#[should_panic]
fn a_slot_past_the_pool_has_no_address() {
    let mut slab = vec![0_u8; SLOT * SLOTS as usize];
    let pool = Pool::new(slab.as_mut_ptr(), slab.len(), SLOT, SLOTS).unwrap();
    pool.at(SLOTS);
}

/// A new pool's slots are dirty to their end, and a slot keeps the
/// watermark its holder set while it is free.
#[test]
fn a_slot_keeps_its_dirty_watermark() {
    let mut slab = vec![0_u8; SLOT * SLOTS as usize];
    let pool = Pool::new(slab.as_mut_ptr(), slab.len(), SLOT, SLOTS).unwrap();
    assert_eq!(pool.slot_bytes(), SLOT);
    assert!((0..SLOTS).all(|slot| pool.dirty(slot) == SLOT));
    let mut slots = [0; 2];
    assert!(pool.take(&mut slots));
    pool.mark(slots[0], 0);
    pool.mark(slots[1], 9);
    pool.give(&slots);
    assert!(pool.take(&mut slots));
    assert_eq!((pool.dirty(slots[0]), pool.dirty(slots[1])), (0, 9));
    pool.mark(slots[1], SLOT);
    assert_eq!((pool.dirty(slots[0]), pool.dirty(slots[1])), (0, SLOT));
    assert_eq!(pool.dirty(SLOTS - 1), SLOT);
}

#[test]
#[should_panic]
fn a_watermark_ends_within_its_slot() {
    let mut slab = vec![0_u8; SLOT * SLOTS as usize];
    let pool = Pool::new(slab.as_mut_ptr(), slab.len(), SLOT, SLOTS).unwrap();
    pool.mark(0, SLOT + 1);
}

#[test]
#[should_panic]
fn a_slot_past_the_pool_has_no_watermark() {
    let mut slab = vec![0_u8; SLOT * SLOTS as usize];
    let pool = Pool::new(slab.as_mut_ptr(), slab.len(), SLOT, SLOTS).unwrap();
    pool.dirty(SLOTS);
}

/// A pool over the first part of a longer slab grows by the slots behind
/// its own, as far as the slab has room: the new slots are taken after
/// those that were free, in slab order, and each is where its index says.
#[test]
fn a_pool_grows_into_the_room_behind_its_slots() {
    const ROOM: u16 = 5;
    let mut slab = vec![0_u8; SLOT * (SLOTS + ROOM) as usize];
    let base = slab.as_mut_ptr();
    let pool = Pool::reserved(base, slab.len(), SLOT, SLOTS).unwrap();
    assert_eq!(pool.reserve(), SLOT * (SLOTS + ROOM) as usize);
    assert_eq!(
        (pool.free(), pool.bytes()),
        (SLOTS as usize, SLOT * SLOTS as usize)
    );
    let mut held = [u16::MAX; SLOTS as usize - 2];
    assert!(pool.take(&mut held));
    // More than the room is refused, and adds nothing.
    assert!(!pool.grow(ROOM + 1));
    assert_eq!(pool.free(), 2);
    assert!(pool.grow(3));
    assert_eq!(
        (pool.free(), pool.bytes()),
        (5, SLOT * (SLOTS + 3) as usize)
    );
    let mut next = [u16::MAX; 5];
    assert!(pool.take(&mut next));
    assert_eq!(next, [SLOTS - 2, SLOTS - 1, SLOTS, SLOTS + 1, SLOTS + 2]);
    assert_eq!(
        pool.at(SLOTS + 2),
        base.wrapping_add((SLOTS + 2) as usize * SLOT)
    );
    // A new slot's watermark is its whole length, as any slot's is at first.
    assert_eq!(pool.dirty(SLOTS), SLOT);
    assert!(pool.grow(ROOM - 3));
    assert!(!pool.grow(1));
    assert_eq!(pool.free(), (ROOM - 3) as usize);
}

/// The slots a folder gave back are a list of their own, which a take does
/// not see: only `reuse` takes them, in the order they came back.
#[test]
fn recycled_slots_are_reused_in_the_order_they_came_back() {
    let mut slab = vec![0_u8; SLOT * SLOTS as usize];
    let pool = Pool::new(slab.as_mut_ptr(), slab.len(), SLOT, SLOTS).unwrap();
    let mut held = [u16::MAX; SLOTS as usize];
    assert!(pool.take(&mut held));
    assert_eq!(pool.reuse(), None);
    for slot in [7, 2, 9] {
        pool.recycle(slot);
    }
    assert_eq!(pool.free(), 0);
    assert!(!pool.take(&mut [0]));
    assert_eq!(
        [pool.reuse(), pool.reuse(), pool.reuse(), pool.reuse()],
        [Some(7), Some(2), Some(9), None]
    );
}

/// Link-thread-local recycle staging preserves strict FIFO order behind any
/// slots already queued in `recycled`, serves `reuse_batch` without losing
/// order, and flushes remaining slots back to `recycled` when dropped.
#[test]
fn local_recycle_stages_fifo_and_flushes_on_drop() {
    let mut slab = vec![0_u8; SLOT * SLOTS as usize];
    let pool = Pool::new(slab.as_mut_ptr(), slab.len(), SLOT, SLOTS).unwrap();
    let mut held = [u16::MAX; SLOTS as usize];
    assert!(pool.take(&mut held));
    // Pre-existing recycled slot precedes anything staged during a collect.
    pool.recycle(1);
    {
        let _guard = pool.local_recycle();
        // A nested guard on the same thread falls back cleanly.
        let _nested = pool.local_recycle();
        pool.recycle(5);
        pool.recycle(3);
        pool.recycle(8);
        let mut batch = [u16::MAX; 2];
        assert_eq!(pool.reuse_batch(&mut batch), 2);
        assert_eq!(batch, [1, 5]);
        // Remaining staged slots [3, 8] flush into `recycled` on drop.
    }
    let mut rest = [u16::MAX; 4];
    assert_eq!(pool.reuse_batch(&mut rest), 2);
    assert_eq!(&rest[..2], &[3, 8]);
    assert_eq!(pool.reuse(), None);
}

/// Completed control slots whose dirty watermark is within `CLEAN_BYTES`
/// are kept aside in the bounded clean sub-pool for `take_clean()`, while
/// `take()` / `take_up_to()` prefer general slots and spill into clean
/// slots rather than starving when general slots run out.
#[test]
fn clean_subpool_serves_control_slots_without_starving_general_takes() {
    const CELL_SLOT: usize = crate::protocol::TLShareCellSlotBytes as usize;
    const COUNT: u16 = 24;
    let mut slab = vec![0_u8; CELL_SLOT * COUNT as usize];
    let pool = Pool::new(slab.as_mut_ptr(), slab.len(), CELL_SLOT, COUNT).unwrap();
    let mut all = [0_u16; COUNT as usize];
    assert!(pool.take(&mut all));
    assert_eq!(pool.take_clean(), None);

    // Mark two control slots clean and one dirty past CLEAN_BYTES.
    pool.mark(0, 64);
    pool.mark(1, CLEAN_BYTES);
    pool.mark(2, CLEAN_BYTES + 1);
    pool.give_completed(&[3, 4], &[0, 1, 2]);
    assert_eq!(pool.free(), 5);

    // `take` prefers general slots (`slots`: 3, 4, and dirty overflow 2).
    let mut general = [u16::MAX; 3];
    assert!(pool.take(&mut general));
    assert!(!general.contains(&0) && !general.contains(&1));
    assert_eq!(pool.free(), 2);

    // `take_clean` pops clean control slots directly.
    assert_eq!(pool.take_clean(), Some(0));
    assert_eq!(pool.free(), 1);

    // When general slots are empty, `take` and `take_up_to` spill into clean.
    let mut spilled = [u16::MAX; 2];
    assert_eq!(pool.take_up_to(&mut spilled), 1);
    assert_eq!(spilled[0], 1);
    assert_eq!(pool.free(), 0);
    assert_eq!(pool.take_clean(), None);

    // Reserve caps at CLEAN_RESERVE; overflow goes to general slots.
    for slot in 0..COUNT {
        pool.mark(slot, 64);
    }
    pool.give_completed(&[], &all);
    assert_eq!(pool.free(), COUNT as usize);
    let mut clean_taken = 0;
    while pool.take_clean().is_some() {
        clean_taken += 1;
    }
    assert_eq!(clean_taken, CLEAN_RESERVE);
    assert_eq!(pool.free(), COUNT as usize - CLEAN_RESERVE);
}

/// `take_reserving` atomically enforces `out.len() + reserve` under one lock
/// (including across clean + general sub-pools), leaving the pool untouched
/// when short or overflowing, and `take_control` prefers clean slots before
/// falling back to general slots in one lock acquisition.
#[test]
fn take_reserving_and_take_control_enforce_headroom_and_clean_preference() {
    const CELL_SLOT: usize = crate::protocol::TLShareCellSlotBytes as usize;
    const COUNT: u16 = 8;
    let mut slab = vec![0_u8; CELL_SLOT * COUNT as usize];
    let pool = Pool::new(slab.as_mut_ptr(), slab.len(), CELL_SLOT, COUNT).unwrap();
    let mut all = [0_u16; COUNT as usize];
    assert!(pool.take(&mut all));
    pool.mark(0, 64);
    pool.mark(1, 64);
    pool.give_completed(&[2, 3, 4], &[0, 1]);
    assert_eq!(pool.free(), 5);

    // Overflowing `out.len() + reserve` fails without taking anything.
    let mut out = [u16::MAX; 2];
    assert!(!pool.take_reserving(&mut out, usize::MAX));
    assert_eq!(pool.free(), 5);
    // One short of `out.len() + reserve` (2 + 4 = 6 > 5) takes nothing.
    assert!(!pool.take_reserving(&mut out, 4));
    assert_eq!(pool.free(), 5);
    // Exact boundary (2 + 3 = 5) succeeds, taking from general slots first.
    assert!(pool.take_reserving(&mut out, 3));
    assert!(!out.contains(&0) && !out.contains(&1));
    assert_eq!(pool.free(), 3);
    // Empty slice always succeeds without changing free count.
    assert!(pool.take_reserving(&mut [], 100));
    assert_eq!(pool.free(), 3);

    // `take_control` pops clean slots first, then falls back to general slots.
    assert_eq!(pool.take_control(), Some(0));
    assert_eq!(pool.take_control(), Some(1));
    assert!(pool.take_control().is_some());
    assert_eq!(pool.take_control(), None);
    assert_eq!(pool.free(), 0);
}
