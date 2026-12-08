//! A registered slab as slots of one length, and the list of those that are
//! free. A slot is in one place at a time: this list, the transaction that
//! took it, or the table of the cache bank that transaction handed it to.
//! The pool does not know which; whoever holds a slot gives it back once
//! nothing reads it and no posted receive or SEND names it.
//!
//! Each slot also has a dirty watermark, for a sender that must zero what
//! follows the bytes it wrote: how many of the slot's leading bytes may be
//! other than zero. Every byte from the watermark to the slot's end is zero.
//! The pool only keeps the number; the slot's holder keeps it true.
//!
//! A link's pool grows: its slab is the first part of a longer object, and
//! each folder mounted through the link adds an extent's slots (`grow`).
//!
//! A link's pool also keeps a second list, of slots that held a cell a
//! folder's extension read and reads no more (`recycle`). Only the link's
//! receives take them (`reuse`), ahead of the free slots and in the order
//! they came back, so the cells of a stream land in slots in the order the
//! stream's earlier cells did, which were adjacent.
use std::{
    cell::RefCell,
    collections::VecDeque,
    ptr,
    sync::{
        Mutex, MutexGuard, PoisonError,
        atomic::{AtomicU16, AtomicUsize, Ordering},
    },
};

/// The largest dirty watermark (bytes) a slot may hold and stay in the
/// clean sub-pool kept aside for control cells (header + REQUEST record).
pub(crate) const CLEAN_BYTES: usize =
    crate::protocol::TLShareCellHeaderBytes as usize + crate::region::REQUEST;
/// Maximum number of clean slots held aside for control cells so sending a
/// control cell skips zeroing up to 64 KiB of trailing padding without
/// starving dirty-slot locality.
const CLEAN_RESERVE: usize = 16;

struct Free {
    /// General free slots; the next one taken is the last.
    slots: Vec<u16>,
    /// Clean free slots (`dirty <= CLEAN_BYTES`) kept aside for control
    /// cells, still counted in `Pool::free` and tapped by `take` /
    /// `take_up_to` when `slots` has fewer than requested.
    clean: Vec<u16>,
}

struct LocalRecycle {
    /// The pool currently collecting on this thread, or null outside a
    /// `Link::collect` scope. Never dereferenced: used only for pointer
    /// identity.
    pool: *const Pool,
    slots: VecDeque<u16>,
}

thread_local! {
    /// Per-thread staging queue for slots recycled during `Link::collect`,
    /// avoiding per-cell mutex lock/unlock pairs when `Link::replenish`
    /// immediately reuses those slots on the same link thread.
    static LOCAL_RECYCLE: RefCell<LocalRecycle> = const {
        RefCell::new(LocalRecycle {
            pool: ptr::null(),
            slots: VecDeque::new(),
        })
    };
}

/// Scopes link-thread-local recycle staging for one `Link::collect` call.
/// Any slots still staged when dropped (for example on an early error or
/// when more slots were recycled than receives posted) are flushed in one
/// batch back to `pool.recycled`.
pub(crate) struct RecycleGuard<'a> {
    pool: &'a Pool,
    active: bool,
}
impl Drop for RecycleGuard<'_> {
    fn drop(&mut self) {
        if !self.active {
            return;
        }
        LOCAL_RECYCLE.with(|cell| {
            let mut local = cell.borrow_mut();
            debug_assert_eq!(local.pool, ptr::from_ref(self.pool));
            local.pool = ptr::null();
            if !local.slots.is_empty() {
                let mut recycled = self
                    .pool
                    .recycled
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner);
                recycled.extend(local.slots.drain(..));
                self.pool
                    .recycled_count
                    .store(recycled.len(), Ordering::Release);
            }
        });
    }
}

pub(crate) struct Pool {
    slab: *mut u8,
    slot_bytes: usize,
    /// The slots the pool has, which only grow, up to its watermarks.
    slots: AtomicU16,
    /// The free slots; the next one taken is the last. A leaf lock: its
    /// holder calls nothing.
    free: Mutex<Free>,
    /// Each slot's dirty watermark. Only the slot's holder loads or stores
    /// it, and a slot changes holder through the list's lock or a handover
    /// that orders the two, so the loads and stores need no order of their
    /// own.
    dirty: Box<[AtomicUsize]>,
    /// The slots that came back from a folder, oldest first. A leaf lock.
    recycled: Mutex<VecDeque<u16>>,
    /// Length of `recycled`, updated under `recycled`'s lock with Release
    /// so `reuse` / `reuse_batch` can skip the lock when empty.
    recycled_count: AtomicUsize,
}
// SAFETY: the pool never reads or writes the slab, its list is locked and
// its watermarks are atomic.
unsafe impl Send for Pool {}
// SAFETY: as above.
unsafe impl Sync for Pool {}
impl Pool {
    /// The pool of the first `slots` slots of `slot_bytes` in the slab, all
    /// free. None when the slab does not hold them.
    pub(crate) fn new(
        slab: *mut u8,
        slab_bytes: usize,
        slot_bytes: usize,
        slots: u16,
    ) -> Option<Self> {
        Self::reserved(slab, slab_bytes, slot_bytes, slots)
    }
    /// The pool of the first `slots` slots of `slot_bytes` in the slab, all
    /// free, which can grow to as many slots as `reserve_bytes` hold, and
    /// 65,535 at most. None when the slab does not hold the first.
    pub(crate) fn reserved(
        slab: *mut u8,
        reserve_bytes: usize,
        slot_bytes: usize,
        slots: u16,
    ) -> Option<Self> {
        if slab.is_null()
            || slot_bytes == 0
            || slots == 0
            || reserve_bytes > isize::MAX as usize
            || (slots as usize).checked_mul(slot_bytes)? > reserve_bytes
        {
            return None;
        }
        let room = (reserve_bytes / slot_bytes).min(u16::MAX as usize);
        Some(Self {
            slab,
            slot_bytes,
            slots: AtomicU16::new(slots),
            // A new pool hands its slots out in slab order.
            free: Mutex::new(Free {
                slots: (0..slots).rev().collect(),
                clean: Vec::new(),
            }),
            // It does not know what its slab holds.
            dirty: (0..room).map(|_| AtomicUsize::new(slot_bytes)).collect(),
            recycled: Mutex::new(VecDeque::new()),
            recycled_count: AtomicUsize::new(0),
        })
    }
    /// How many slots the pool has.
    fn slots(&self) -> u16 {
        self.slots.load(Ordering::Acquire)
    }
    /// Adds the `count` slots that follow the pool's own, all free, taken
    /// after the slots that are free now and in slab order: whether the
    /// slab has room for them. Their part of the slab is the caller's to
    /// have registered first. One thread grows a pool.
    pub(crate) fn grow(&self, count: u16) -> bool {
        let slots = self.slots();
        let Some(grown) = slots
            .checked_add(count)
            .filter(|&grown| grown as usize <= self.dirty.len())
        else {
            return false;
        };
        // Under the list's lock, and the count first: a thread that takes
        // one of the new slots finds it counted.
        let mut free = self.list();
        self.slots.store(grown, Ordering::Release);
        free.slots.splice(0..0, (slots..grown).rev());
        true
    }
    /// The bytes of the slab that the pool's slots can come to take, from
    /// its start: those of its slots now and of the room behind them.
    pub(crate) fn reserve(&self) -> usize {
        self.dirty.len() * self.slot_bytes
    }
    /// Enables link-thread-local staging of recycled slots for the duration
    /// of the returned guard. Nested calls on the same thread fall back to
    /// the mutex-backed queue.
    pub(crate) fn local_recycle(&self) -> RecycleGuard<'_> {
        let active = LOCAL_RECYCLE.with(|cell| {
            let mut local = cell.borrow_mut();
            if local.pool.is_null() {
                local.pool = ptr::from_ref(self);
                true
            } else {
                false
            }
        });
        RecycleGuard { pool: self, active }
    }
    /// Gives back a slot whose cell a folder's extension reads no more, for
    /// the link's receives alone.
    pub(crate) fn recycle(&self, slot: u16) {
        debug_assert!(slot < self.slots());
        let staged = LOCAL_RECYCLE.with(|cell| {
            let mut local = cell.borrow_mut();
            if local.pool == ptr::from_ref(self) {
                local.slots.push_back(slot);
                true
            } else {
                false
            }
        });
        if staged {
            return;
        }
        let mut recycled = self.recycled.lock().unwrap_or_else(PoisonError::into_inner);
        recycled.push_back(slot);
        self.recycled_count.store(recycled.len(), Ordering::Release);
    }
    /// Takes the slot that was recycled first, for a receive.
    pub(crate) fn reuse(&self) -> Option<u16> {
        if self.recycled_count.load(Ordering::Acquire) != 0 {
            let mut recycled = self.recycled.lock().unwrap_or_else(PoisonError::into_inner);
            if let Some(slot) = recycled.pop_front() {
                self.recycled_count.store(recycled.len(), Ordering::Release);
                return Some(slot);
            }
        }
        LOCAL_RECYCLE.with(|cell| {
            let mut local = cell.borrow_mut();
            (local.pool == ptr::from_ref(self))
                .then(|| local.slots.pop_front())
                .flatten()
        })
    }
    /// Takes up to `out.len()` recycled slots, oldest first, for receives.
    /// Drains any cross-thread / previously flushed slots in `recycled`
    /// before thread-local staged slots so FIFO order is preserved.
    pub(crate) fn reuse_batch(&self, out: &mut [u16]) -> usize {
        if out.is_empty() {
            return 0;
        }
        let mut taken = 0;
        if self.recycled_count.load(Ordering::Acquire) != 0 {
            let mut recycled = self.recycled.lock().unwrap_or_else(PoisonError::into_inner);
            while taken < out.len()
                && let Some(slot) = recycled.pop_front()
            {
                out[taken] = slot;
                taken += 1;
            }
            self.recycled_count.store(recycled.len(), Ordering::Release);
        }
        if taken < out.len() {
            LOCAL_RECYCLE.with(|cell| {
                let mut local = cell.borrow_mut();
                if local.pool == ptr::from_ref(self) {
                    while taken < out.len()
                        && let Some(slot) = local.slots.pop_front()
                    {
                        out[taken] = slot;
                        taken += 1;
                    }
                }
            });
        }
        taken
    }
    /// The length of each slot.
    pub(crate) fn slot_bytes(&self) -> usize {
        self.slot_bytes
    }
    fn list(&self) -> MutexGuard<'_, Free> {
        self.free.lock().unwrap_or_else(PoisonError::into_inner)
    }
    /// Takes `out.len()` free slots, or none when fewer are free.
    pub(crate) fn take(&self, out: &mut [u16]) -> bool {
        self.take_reserving(out, 0)
    }
    /// Takes `out.len()` free slots in one lock acquisition if at least
    /// `out.len() + reserve` slots are free; otherwise takes none.
    pub(crate) fn take_reserving(&self, out: &mut [u16], reserve: usize) -> bool {
        if out.is_empty() {
            return true;
        }
        let Some(needed) = out.len().checked_add(reserve) else {
            return false;
        };
        let mut free = self.list();
        if free.slots.len() + free.clean.len() < needed {
            return false;
        }
        for slot in out {
            *slot = free.slots.pop().or_else(|| free.clean.pop()).unwrap();
        }
        true
    }
    /// Takes up to `out.len()` free slots in one lock acquisition: how many.
    pub(crate) fn take_up_to(&self, out: &mut [u16]) -> usize {
        if out.is_empty() {
            return 0;
        }
        let mut free = self.list();
        let mut taken = 0;
        while taken < out.len() {
            let Some(slot) = free.slots.pop().or_else(|| free.clean.pop()) else {
                break;
            };
            out[taken] = slot;
            taken += 1;
        }
        taken
    }
    /// Takes one free slot for a control cell in a single lock acquisition,
    /// preferring the clean sub-pool (`dirty <= CLEAN_BYTES`) before falling
    /// back to the general free list.
    pub(crate) fn take_control(&self) -> Option<u16> {
        let mut free = self.list();
        free.clean.pop().or_else(|| free.slots.pop())
    }
    /// Takes one clean slot (`dirty <= CLEAN_BYTES`) from the control-cell
    /// sub-pool, or None when none is held aside.
    #[cfg(test)]
    pub(crate) fn take_clean(&self) -> Option<u16> {
        self.list().clean.pop()
    }
    /// Returns slots this pool handed out. They are taken again in the order
    /// given.
    pub(crate) fn give(&self, slots: &[u16]) {
        if slots.is_empty() {
            return;
        }
        let mut free = self.list();
        debug_assert!(free.slots.len() + free.clean.len() + slots.len() <= self.slots() as usize);
        debug_assert!(slots.iter().all(|slot| {
            *slot < self.slots() && !free.slots.contains(slot) && !free.clean.contains(slot)
        }));
        free.slots.extend(slots.iter().rev());
    }
    /// Returns slots from completed SENDs in one lock: `data` slots return
    /// to the general free list, and `control` slots whose dirty watermark
    /// is at most `CLEAN_BYTES` go into the bounded clean sub-pool (with
    /// any overflow returning to the general free list).
    pub(crate) fn give_completed(&self, data: &[u16], control: &[u16]) {
        if data.is_empty() && control.is_empty() {
            return;
        }
        let mut free = self.list();
        debug_assert!(
            free.slots.len() + free.clean.len() + data.len() + control.len()
                <= self.slots() as usize
        );
        debug_assert!(data.iter().chain(control.iter()).all(|slot| {
            *slot < self.slots() && !free.slots.contains(slot) && !free.clean.contains(slot)
        }));
        free.slots.extend(data.iter().rev());
        for &slot in control.iter().rev() {
            if self.dirty(slot) <= CLEAN_BYTES && free.clean.len() < CLEAN_RESERVE {
                free.clean.push(slot);
            } else {
                free.slots.push(slot);
            }
        }
    }
    /// The bytes of the slab that the pool's slots take, from its start.
    /// Only tests ask.
    #[cfg(test)]
    pub(crate) fn bytes(&self) -> usize {
        self.slots() as usize * self.slot_bytes
    }
    /// Where `slot` starts in the slab.
    pub(crate) fn at(&self, slot: u16) -> *mut u8 {
        assert!(slot < self.slots());
        // SAFETY: new() held every slot within the slab.
        unsafe { self.slab.add(slot as usize * self.slot_bytes) }
    }
    /// How many slots are free.
    pub(crate) fn free(&self) -> usize {
        let free = self.list();
        free.slots.len() + free.clean.len()
    }
    /// The slot's dirty watermark: how many of its leading bytes may be
    /// other than zero. A new pool's slots are dirty to their end, and a
    /// watermark stays with its slot while the slot is free.
    pub(crate) fn dirty(&self, slot: u16) -> usize {
        self.dirty[slot as usize].load(Ordering::Relaxed)
    }
    /// Sets the slot's dirty watermark, as its holder: up, before anything
    /// writes the slot past it, and down, once every byte from `bytes` to
    /// the old watermark is zero.
    pub(crate) fn mark(&self, slot: u16, bytes: usize) {
        assert!(bytes <= self.slot_bytes);
        self.dirty[slot as usize].store(bytes, Ordering::Relaxed);
    }
}

#[cfg(test)]
#[path = "pool_tests.rs"]
mod tests;
