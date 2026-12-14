//! Cache ownership and scheduling policy. The Rust worker owns its cache;
//! native condition primitives serialize these transitions and bank adapters.
//! A bank owns no memory: it holds a table of the slots its data's cells
//! landed in, which a read took from the lane's pool (cells/pool.rs), named
//! to the Agent with its request (cells/port.rs) and handed over at
//! publication, and which go back to the pool when the bank stops holding
//! data.
// Cache policy and state are internal.
#![allow(non_upper_case_globals)]
use crate::cells::pool::Pool;
use crate::protocol::{
    self, TLRangeDepth, TLRangePayloadBytes, TLShareCellPayloadBytes, TLShareMaximumReadBytes,
    TLShareReadBatchMaximum,
};
use crate::{big_endian::u32_at, cell};
use std::{ffi::c_int, mem, ptr, slice, sync::Arc};

// The reader's memory budgets; they do not change wire message or queue
// geometry. Each bank holds 3 MiB of one file range: 144 MiB per lane keeps full
// 72 MiB read-ahead windows for up to two streams (or 48 MiB for three), or a
// batch and the successor requested behind it, beside recent history. The volume
// concurrency suite lays a reader's cache out with the first
// (Tests/RotorFSVolumeVerbs.swift), which cache_tests.rs holds to it.
pub const TLRemoteReaderCacheBankCount: c_int = 48;
pub const TLRemoteReaderRangeBankCount: c_int = 8;
const BANKS: usize = TLRemoteReaderCacheBankCount as usize;
// A batch and the successor requested behind it each reserve up to a full batch.
const _: () = assert!(BANKS >= 2 * TLShareReadBatchMaximum as usize);
const RANGE_BANKS: usize = TLRemoteReaderRangeBankCount as usize;
const BANK_BYTES: u64 = TLRangeDepth as u64 * TLRangePayloadBytes as u64;
const RANGE_BYTES: u64 = RANGE_BANKS as u64 * BANK_BYTES;
/// The slots a bank's table holds at most: one for each cell of a full
/// bank's data.
pub(crate) const CELLS: usize = 48;
const _: () = assert!(CELLS as u64 * TLShareCellPayloadBytes as u64 == BANK_BYTES);
const PAYLOAD: u64 = TLShareCellPayloadBytes as u64;
/// Where a cell's payload starts in its slot, and where its header names the
/// payload's length (TLShareCellHeader.payloadBytes).
const HEADER: usize = protocol::TLShareCellHeaderBytes as usize;
const PAYLOAD_BYTES_AT: usize = mem::offset_of!(protocol::TLShareCellHeader, payloadBytes);
const RECEIVES: usize = protocol::TLShareCellReceiveDepth as usize;
/// The slots of a lane's pool, which is the whole slab of the region the
/// lane shares with the Agent: every bank's full table, and 164 beside
/// them, room for the cells a write prepares, counted as a slot for each
/// receive, two SEND depths and eight control cells. The region keeps the
/// count (region::TLRegionSlots). A request's cells are bounded, so a slot
/// is always free or evictable for one.
pub(crate) const SLOTS: usize =
    BANKS * CELLS + RECEIVES + 2 * protocol::TLShareCellSendDepth as usize + 8;
const _: () = assert!(SLOTS == 2468 && SLOTS <= u16::MAX as usize);

pub(crate) const RotorFSCacheFree: u64 = 0;
pub(crate) const RotorFSCacheReserved: u64 = 1;
pub(crate) const RotorFSCacheReady: u64 = 2;
pub(crate) const RotorFSCacheCurrent: u64 = 3;
pub(crate) const RotorFSCacheExplicitDemand: u64 = 0;
pub(crate) const RotorFSCacheExplicitPrefetch: u64 = 1;
pub(crate) const RotorFSCacheDemand: u64 = 2;
pub(crate) const RotorFSCachePrefetch: u64 = 3;
pub(crate) const RotorFSCacheUnavailable: u64 = 0;
pub(crate) const RotorFSCacheWait: u64 = 1;
pub(crate) const RotorFSCacheHit: u64 = 2;

/// Any dense run streams: its queued demand shares the lane rather than
/// pausing other files' speculation, so streams that start together can all
/// ramp. This reads the policy's window, never the pooled cap below, which
/// itself depends on how many requests stream.
pub(crate) fn streams(ahead: u64) -> bool {
    ahead != 0
}
/// Per-lane read-ahead for one of `sharers` files streaming on a lane: its
/// whole-bank share of the 144 MiB pool, so 72, 48 and 36 MiB for two, three
/// and four; up to two keep the full 72 MiB policy window, three get 48 MiB,
/// and four get 36 MiB. The floor is one
/// bank, not a refill range: a range each would need 168 MiB for seven
/// streams, and a smaller window does not stall because begin refills once
/// half the window is free, in correspondingly smaller ranges.
pub(crate) fn pool_share(sharers: usize) -> u64 {
    (BANKS / sharers.max(1)).max(1) as u64 * BANK_BYTES
}

pub struct Cache {
    states: [u8; BANKS],
    offsets: [u64; BANKS],
    lengths: [u32; BANKS],
    handles: [u64; BANKS],
    speculative: [bool; BANKS],
    consumed_to: [u64; BANKS],
    owned: [bool; BANKS],
    ages: [u64; BANKS],
    clock: u64,
    stream_banks: [u32; RANGE_BANKS],
    stream_count: u32,
    stream_cursor: u32,
    stream_handle: u64,
    stream_offset: u64,
    stream_end: u64,
    stream_speculative: bool,
    /// Pre-staged successor stream range reserved on the second read seat
    /// while the active stream range is finishing: its banks stay owned and
    /// reserved until promoted into `stream_*` or aborted.
    staged_banks: [u32; RANGE_BANKS],
    staged_count: u32,
    staged_handle: u64,
    staged_offset: u64,
    staged_end: u64,
    handle: u64,
    ahead: u64,
    /// One exact page, consumed by admission. It never advances high_water
    /// or opens a contiguous window.
    pub(crate) next_page: Option<(u64, usize)>,
    high_water: u64,
    ready: u32,
    current: u32,
    discard: bool,
    pub(crate) in_flight: bool,
    /// Reserved batch transactions: the lane's current one and at most one
    /// successor requested behind it. in_flight holds while any remains.
    batches: u8,
    waiting: bool,
    waiting_handle: u64,
    waiting_offset: u64,
    current_ready: bool,
    /// Each bank's slots, in the order of its data: the first `held` of its
    /// table, one for each cell. Only a published bank holds any.
    tables: [[u16; CELLS]; BANKS],
    held: [u8; BANKS],
    /// Pre-resolved read-only link-slab base, stride and slot offsets for
    /// published banks validated through a `Port` at publication: `resolved_base`
    /// is null when a bank was published without a port or failed resolution.
    resolved_base: [*const u8; BANKS],
    resolved_stride: [u32; BANKS],
    resolved_slots: [[u16; CELLS]; BANKS],
    /// The pool the tables' slots came from, and the slab it lies over.
    pool: Option<Bound>,
}
/// A lane's pool, with the slab and the slot length it was made for.
struct Bound {
    pool: Arc<Pool>,
    slab: usize,
    slab_bytes: usize,
    slot_bytes: u32,
}
impl Default for Cache {
    fn default() -> Self {
        Self {
            states: [0; BANKS],
            offsets: [0; BANKS],
            lengths: [0; BANKS],
            handles: [0; BANKS],
            speculative: [false; BANKS],
            consumed_to: [0; BANKS],
            owned: [false; BANKS],
            ages: [0; BANKS],
            clock: 0,
            stream_banks: [0; RANGE_BANKS],
            stream_count: 0,
            stream_cursor: 0,
            stream_handle: 0,
            stream_offset: 0,
            stream_end: 0,
            stream_speculative: false,
            staged_banks: [0; RANGE_BANKS],
            staged_count: 0,
            staged_handle: 0,
            staged_offset: 0,
            staged_end: 0,
            handle: 0,
            ahead: 0,
            next_page: None,
            high_water: 0,
            ready: 0,
            current: 0,
            discard: false,
            in_flight: false,
            batches: 0,
            waiting: false,
            waiting_handle: 0,
            waiting_offset: 0,
            current_ready: false,
            tables: [[0; CELLS]; BANKS],
            held: [0; BANKS],
            resolved_base: [ptr::null(); BANKS],
            resolved_stride: [0; BANKS],
            resolved_slots: [[0; CELLS]; BANKS],
            pool: None,
        }
    }
}
#[derive(Default, Clone, Copy)]
pub struct Range {
    pub(crate) handle: u64,
    pub(crate) offset: u64,
    pub(crate) length: u64,
}
/// Bounded-inline set of distinct file handles: stays on the stack for up to
/// eight concurrent streaming files and spills only beyond that.
#[derive(Default)]
pub(crate) struct HandleSet {
    inline: [u64; 8],
    len: usize,
    overflow: Vec<u64>,
}
impl HandleSet {
    pub(crate) fn insert(&mut self, handle: u64) {
        if self.contains(handle) {
            return;
        }
        if self.len < self.inline.len() {
            self.inline[self.len] = handle;
            self.len += 1;
        } else {
            self.overflow.push(handle);
        }
    }
    pub(crate) fn contains(&self, handle: u64) -> bool {
        self.inline[..self.len].contains(&handle) || self.overflow.contains(&handle)
    }
    pub(crate) fn len(&self) -> usize {
        self.len + self.overflow.len()
    }
}
/// Pre-resolved cell locations in the link's read-only slab for one bank,
/// validated once at publication so `copy_bytes` reads neither the shared
/// `TLRegionHead::cells` table nor per-cell headers.
#[derive(Clone, Copy)]
pub(crate) struct ResolvedBank {
    base: *const u8,
    stride: u32,
    slots: [u16; CELLS],
}
/// Resolves and validates `slots` for a `length`-byte bank once through
/// `port`, checking each cell's link-slab bounds (`Port::cell`) and header
/// `payloadBytes` against `length`. Returns `None` without a port, for
/// invalid geometry, or if any cell is missing or has an unexpected payload
/// length (leaving `copy_bytes` to run its fallback validation).
pub(crate) fn resolve_bank(
    port: Option<&crate::cells::port::Port>,
    slots: &[u16],
    length: u32,
) -> Option<ResolvedBank> {
    let port = port?;
    let count = slots.len();
    if length == 0
        || u64::from(length) > BANK_BYTES
        || count == 0
        || count > CELLS
        || count as u64 != cell::cells(u64::from(length))
    {
        return None;
    }
    let stride = port.slot_bytes();
    if (stride as u64) < protocol::TLShareCellBytes as u64 {
        return None;
    }
    let stride_u32 = u32::try_from(stride).ok()?;
    let mut ptrs = [ptr::null::<u8>(); CELLS];
    let mut min_ptr = ptr::null::<u8>();
    let mut remaining = length;
    for (index, &slot) in slots.iter().enumerate() {
        let cell = port.cell(slot)?;
        let expected = remaining.min(PAYLOAD as u32);
        // SAFETY: `port.cell` verified this slot lies within the port's live
        // read-only link-slab mapping, and the Agent verified and published
        // the cell before the caller observed it ready.
        let header = unsafe { slice::from_raw_parts(cell, HEADER) };
        if u32_at(header, PAYLOAD_BYTES_AT) != expected {
            return None;
        }
        ptrs[index] = cell;
        if index == 0 || cell.addr() < min_ptr.addr() {
            min_ptr = cell;
        }
        remaining -= expected;
    }
    let mut resolved = [0_u16; CELLS];
    for (dst, &cell) in resolved[..count].iter_mut().zip(&ptrs[..count]) {
        // SAFETY: every pointer returned by `port.cell` lies within the same
        // read-only link-slab mapping (`Port::link`), bounded by `isize::MAX`.
        let byte_delta = unsafe { cell.offset_from(min_ptr) };
        if byte_delta < 0 || !(byte_delta as usize).is_multiple_of(stride) {
            return None;
        }
        *dst = u16::try_from(byte_delta as usize / stride).ok()?;
    }
    Some(ResolvedBank {
        base: min_ptr,
        stride: stride_u32,
        slots: resolved,
    })
}
/// A pinned bank as a copy reads it, outside the condition: its range and
/// the slots that hold it, one for each cell. When `base` is non-null,
/// `slots` holds pre-resolved link-slab slot offsets from `base` in units of
/// `stride`, and every cell's header length was verified at publication.
/// `consumed` is the bank's speculative read-ahead frontier relative to
/// `offset` at pin time, or `u32::MAX` for a non-speculative bank.
#[derive(Clone, Copy)]
pub struct CopyView {
    pub(crate) offset: u64,
    pub(crate) base: *const u8,
    pub(crate) length: u32,
    pub(crate) stride: u32,
    pub(crate) consumed: u32,
    pub(crate) slots: [u16; CELLS],
}
const _: () = assert!(size_of::<CopyView>() <= 128);
impl Default for CopyView {
    fn default() -> Self {
        Self {
            offset: 0,
            base: ptr::null(),
            length: 0,
            stride: 0,
            consumed: u32::MAX,
            slots: [0; CELLS],
        }
    }
}
impl Cache {
    pub(crate) fn select(&mut self, handle: u64, offset: u64, ahead: u64) {
        if self.handle != handle {
            self.unpin();
            self.handle = handle;
        }
        self.high_water = offset;
        self.ahead = ahead.min(3 * RANGE_BYTES);
        self.next_page = None;
    }
    /// Advances or resets the sequential frontier for the already-selected
    /// file without changing its handle or read-ahead window.
    pub(crate) fn set_high_water(&mut self, offset: u64) {
        self.high_water = offset;
    }
    /// Whether `begin()` can admit a new stream range right now.
    pub(crate) fn can_begin(&self) -> bool {
        !self.in_flight && !self.discard
    }
    /// An ordinary stream range, not a batch, owns the lane's CQ.
    pub(crate) fn producing(&self) -> bool {
        self.in_flight && self.batches == 0
    }
    /// Whether an in-flight stream range (or its pre-staged contiguous
    /// successor) is already fetching `[offset, offset + length)` of `handle`.
    pub(crate) fn producing_covers(&self, handle: u64, offset: u64, length: usize) -> bool {
        if !self.producing() {
            return false;
        }
        let Some(end) = offset.checked_add(length as u64) else {
            return false;
        };
        if self.stream_handle == handle {
            let reach = if self.staged_count != 0
                && self.staged_handle == handle
                && self.staged_offset == self.stream_end
            {
                self.staged_end
            } else {
                self.stream_end
            };
            if offset >= self.stream_offset && end <= reach {
                return true;
            }
        }
        self.staged_count != 0
            && self.staged_handle == handle
            && offset >= self.staged_offset
            && end <= self.staged_end
    }
    pub(crate) fn speculates(&self) -> bool {
        self.ahead != 0 || self.next_page.is_some()
    }
    /// Read-ahead its stream has not read through yet.
    /// Files other than `selected` that hold unread read-ahead here.
    pub(crate) fn window_owners(&self, selected: u64, owners: &mut HandleSet) {
        for bank in 0..BANKS {
            let handle = self.handles[bank];
            if handle != selected
                && matches!(
                    self.states[bank] as u64,
                    RotorFSCacheReady | RotorFSCacheCurrent
                )
                && self.unread(bank)
            {
                owners.insert(handle);
            }
        }
    }
    fn unread(&self, bank: usize) -> bool {
        self.speculative[bank]
            && self.consumed_to[bank] < self.offsets[bank] + self.lengths[bank] as u64
    }
    /// Demand and batch fills recycle consumed history and demand data before
    /// recent read-ahead that its stream has not reached yet: another file's
    /// batch must not evict the front of a 72 MiB window. Protection lapses 96
    /// touches (publications, batch entries, foreground hits) after
    /// publication, so an abandoned window falls back to age order. Read-ahead
    /// never takes another file's unread banks, lapsed or not. Oldest first
    /// within each class.
    fn victim_rank(&self, bank: usize) -> (bool, u64) {
        let recent =
            self.unread(bank) && self.clock.wrapping_sub(self.ages[bank]) < 2 * BANKS as u64;
        (recent, self.ages[bank])
    }
    /// The lane's pool over the slab its transport holds, all of it, made
    /// when the cache has none for that slab; none when the slab does not
    /// hold the pool's slots. A lane's slab changes only with its port,
    /// after restart(). Should another slab appear without one, no
    /// table names a slot of it: its pool starts full and every published
    /// bank is dropped.
    pub(crate) fn pool(
        &mut self,
        slab: *mut u8,
        slab_bytes: usize,
        slot_bytes: u32,
    ) -> Option<Arc<Pool>> {
        if let Some(bound) = &self.pool
            && (bound.slab, bound.slab_bytes, bound.slot_bytes)
                == (slab as usize, slab_bytes, slot_bytes)
        {
            return Some(Arc::clone(&bound.pool));
        }
        let pool = Arc::new(Pool::new(
            slab,
            slab_bytes,
            slot_bytes as usize,
            SLOTS as u16,
        )?);
        if self.pool.is_some() {
            self.held = [0; BANKS];
            self.resolved_base = [ptr::null(); BANKS];
            for state in &mut self.states {
                if matches!(*state as u64, RotorFSCacheReady | RotorFSCacheCurrent) {
                    *state = RotorFSCacheFree as u8;
                }
            }
            self.ready = 0;
            self.current_ready = false;
        }
        self.pool = Some(Bound {
            pool: Arc::clone(&pool),
            slab: slab as usize,
            slab_bytes,
            slot_bytes,
        });
        Some(pool)
    }
    /// Whether no bank holds data and no read holds a slot: every slot is
    /// free.
    pub(crate) fn idle(&self) -> bool {
        self.held.iter().all(|held| *held == 0)
            && self
                .pool
                .as_ref()
                .is_none_or(|bound| bound.pool.free() == SLOTS)
    }
    /// Returns a bank's slots to the pool: the bank stops holding data.
    fn vacate(&mut self, bank: usize) {
        self.resolved_base[bank] = ptr::null();
        let held = mem::take(&mut self.held[bank]) as usize;
        if let Some(bound) = &self.pool {
            bound.pool.give(&self.tables[bank][..held]);
        }
    }
    /// Every bank's slots go back to the pool, which the cache keeps.
    pub(crate) fn reset(&mut self) {
        for bank in 0..BANKS {
            self.vacate(bank);
        }
        let (clock, pool) = (self.clock, self.pool.take());
        *self = Self::default();
        self.clock = clock;
        self.pool = pool;
    }
    /// reset(), after the lane's port went. Its slab's pool goes
    /// with it, and with the pool the slots a failed batch never returned;
    /// the next transport's pool starts full.
    pub(crate) fn restart(&mut self) {
        self.reset();
        self.pool = None;
    }
    /// The caller excludes foreground reads of this handle. Other handles may
    /// still copy their pinned banks. Never free a bank owned by any DMA job;
    /// a matching admitted stream must be joined, then this operation repeated.
    pub(crate) fn retire_handle(&mut self, handle: u64) -> bool {
        if self.handle == handle {
            self.ahead = 0;
            self.next_page = None;
        }
        for bank in 0..BANKS {
            if self.handles[bank] != handle || self.owned[bank] {
                continue;
            }
            if self.states[bank] as u64 == RotorFSCacheReady {
                self.ready -= 1;
            } else if self.current_ready && self.current as usize == bank {
                self.current_ready = false;
            }
            self.vacate(bank);
            self.states[bank] = RotorFSCacheFree as u8;
            self.handles[bank] = 0;
            self.lengths[bank] = 0;
        }
        self.in_flight
            && ((self.stream_count != 0 && self.stream_handle == handle)
                || (self.staged_count != 0 && self.staged_handle == handle))
    }
    pub(crate) fn begin(
        &mut self,
        file_size: u64,
        mut offset: u64,
        mut desired: u64,
        mode: u32,
    ) -> Range {
        if self.in_flight || self.discard {
            return Range::default();
        }
        let page = mode as u64 == RotorFSCachePrefetch && self.next_page.is_some();
        let prefetch = match mode as u64 {
            RotorFSCacheExplicitDemand => false,
            RotorFSCacheExplicitPrefetch => true,
            RotorFSCacheDemand => false,
            RotorFSCachePrefetch if let Some((next, bytes)) = self.next_page.take() => {
                if self.contains(next) {
                    return Range::default();
                }
                offset = next;
                desired = bytes as u64;
                true
            }
            RotorFSCachePrefetch => {
                if self.ahead == 0 {
                    return Range::default();
                }
                offset = self.high_water;
                while let Some(bank) = self.find(offset) {
                    offset = self.offsets[bank] + self.lengths[bank] as u64;
                }
                desired = self
                    .high_water
                    .saturating_add(self.ahead)
                    .saturating_sub(offset);
                // Refill in half-window ranges: chasing every consumed
                // megabyte pays a control round trip per small range and caps
                // a lane's stream rate.
                if desired < (self.ahead / 2).min(RANGE_BYTES) {
                    return Range::default();
                }
                true
            }
            _ => return Range::default(),
        };
        if offset >= file_size {
            return Range::default();
        }
        let mut length = (file_size - offset)
            .min(desired)
            .min(RANGE_BYTES)
            .min(TLShareMaximumReadBytes as u64);
        // Stop at an already cached span rather than fetching its bytes again.
        for bank in 0..BANKS {
            if self.handles[bank] == self.handle
                && matches!(
                    self.states[bank] as u64,
                    RotorFSCacheReady | RotorFSCacheCurrent
                )
                && self.offsets[bank] > offset
            {
                length = length.min(self.offsets[bank] - offset);
            }
        }
        // Skip a page that crosses EOF or overlaps an existing bank.
        if length == 0 || (page && length != desired) {
            return Range::default();
        }
        let needed = length.div_ceil(BANK_BYTES) as usize;
        let mut chosen = [0; RANGE_BANKS];
        let mut selected = [false; BANKS];
        let mut count = 0;
        for (bank, used) in selected.iter_mut().enumerate() {
            if count == needed {
                break;
            }
            if self.states[bank] as u64 == RotorFSCacheFree && !self.owned[bank] {
                chosen[count] = bank as u32;
                *used = true;
                count += 1;
            }
        }
        // Demand-sized fills can occupy all banks with less than RANGE_BYTES
        // of useful history. Read-ahead recycles the selected file's consumed
        // or distant banks first, then another file's demand banks or
        // read-ahead its stream has read through, oldest first. It never takes
        // another file's unread read-ahead, however old, so streams sharing a
        // lane's pool never evict the fronts of each other's windows. Only
        // demand and batch fills reclaim an abandoned window, by victim_rank.
        let history = self.high_water;
        let future_guard = self.ahead.max(2 * RANGE_BYTES);
        let rank = |bank: usize| {
            (
                prefetch && self.handles[bank] != self.handle,
                self.victim_rank(bank),
            )
        };
        while count < needed {
            let mut oldest: Option<usize> = None;
            for (bank, used) in selected.iter().enumerate() {
                if *used || self.owned[bank] || self.states[bank] as u64 != RotorFSCacheReady {
                    continue;
                }
                let old_history = self.offsets[bank] <= history
                    && self.lengths[bank] as u64 <= history - self.offsets[bank];
                let future = self.offsets[bank] >= self.high_water
                    && self.offsets[bank] - self.high_water >= future_guard;
                let reusable = if self.handles[bank] == self.handle {
                    old_history || future
                } else {
                    !self.unread(bank)
                };
                if prefetch && (!reusable || (page && self.unread(bank))) {
                    continue;
                }
                if oldest.is_none_or(|prior| rank(bank) < rank(prior)) {
                    oldest = Some(bank);
                }
            }
            let Some(bank) = oldest else {
                // Read-ahead takes what the pool can spare now; a demand
                // range still needs all of its banks.
                if prefetch && count != 0 {
                    length = length.min(count as u64 * BANK_BYTES);
                    break;
                }
                return Range::default();
            };
            selected[bank] = true;
            chosen[count] = bank as u32;
            count += 1;
        }
        // Commit only after the entire range has storage. Failed admission
        // cannot evict data or change the sequential frontier.
        if !prefetch {
            self.high_water = offset;
        }
        for (index, bank) in chosen[..count].iter().enumerate() {
            let bank = *bank as usize;
            if self.states[bank] as u64 == RotorFSCacheReady {
                self.ready -= 1;
            }
            self.vacate(bank);
            self.states[bank] = RotorFSCacheReserved as u8;
            self.owned[bank] = true;
            self.stream_banks[index] = bank as u32;
        }
        self.stream_count = count as u32;
        self.stream_cursor = 0;
        self.in_flight = true;
        self.stream_handle = self.handle;
        self.stream_offset = offset;
        self.stream_end = offset + length;
        // Count the transfer as prefetch. A lone page is evictable like
        // demand data and earns no credit toward a dense stream's window.
        self.stream_speculative = prefetch && !page;
        crate::read_profile::record_range(prefetch, length);
        Range {
            handle: self.handle,
            offset,
            length,
        }
    }
    /// Reserves banks for the next contiguous sequential prefetch range while
    /// an active stream range is still finishing, so `port_read` can pre-open
    /// it on the second read seat ahead of the closing ACK. Never evicts
    /// active/owned banks or another file's unread read-ahead, and requires
    /// active forward consumption progress past the start of the ahead window.
    pub(crate) fn begin_staged(
        &mut self,
        file_size: u64,
    ) -> Option<(Range, [u32; RANGE_BANKS], usize)> {
        if !self.producing()
            || self.stream_count == 0
            || self.staged_count != 0
            || self.discard
            || self.stream_handle != self.handle
            || self.ahead < RANGE_BYTES
        {
            return None;
        }
        let offset = self.stream_end;
        let desired = self
            .high_water
            .saturating_add(self.ahead)
            .saturating_sub(offset);
        if offset >= file_size || desired < (self.ahead / 2).min(RANGE_BYTES) {
            return None;
        }
        let mut length = (file_size - offset)
            .min(desired)
            .min(RANGE_BYTES)
            .min(TLShareMaximumReadBytes as u64);
        // Stop at an already cached span rather than fetching its bytes again.
        for bank in 0..BANKS {
            if self.handles[bank] == self.handle
                && matches!(
                    self.states[bank] as u64,
                    RotorFSCacheReady | RotorFSCacheCurrent
                )
                && self.offsets[bank] > offset
            {
                length = length.min(self.offsets[bank] - offset);
            }
        }
        if length == 0 || self.find(offset).is_some() {
            return None;
        }
        // Allow staging while a foreground reader waits for an offset covered
        // by the active range or this staged successor, but decline seeks
        // outside `[stream_offset, offset + length)` or on another handle.
        if self.waiting
            && (self.waiting_handle != self.stream_handle
                || self.waiting_offset < self.stream_offset
                || self.waiting_offset >= offset + length)
        {
            return None;
        }
        let needed = length.div_ceil(BANK_BYTES) as usize;
        let mut chosen = [0; RANGE_BANKS];
        let mut selected = [false; BANKS];
        let mut count = 0;
        for (bank, used) in selected.iter_mut().enumerate() {
            if count == needed {
                break;
            }
            if self.states[bank] as u64 == RotorFSCacheFree && !self.owned[bank] {
                chosen[count] = bank as u32;
                *used = true;
                count += 1;
            }
        }
        let history = self.high_water;
        let future_guard = self.ahead.max(2 * RANGE_BYTES);
        let rank = |bank: usize| (self.handles[bank] != self.handle, self.victim_rank(bank));
        while count < needed {
            let mut oldest: Option<usize> = None;
            for (bank, used) in selected.iter().enumerate() {
                if *used || self.owned[bank] || self.states[bank] as u64 != RotorFSCacheReady {
                    continue;
                }
                let old_history = self.offsets[bank] <= history
                    && self.lengths[bank] as u64 <= history - self.offsets[bank];
                let future = self.offsets[bank] >= self.high_water
                    && self.offsets[bank] - self.high_water >= future_guard;
                let reusable = if self.handles[bank] == self.handle {
                    old_history || future
                } else {
                    !self.unread(bank)
                };
                if !reusable {
                    continue;
                }
                if oldest.is_none_or(|prior| rank(bank) < rank(prior)) {
                    oldest = Some(bank);
                }
            }
            let bank = oldest?;
            selected[bank] = true;
            chosen[count] = bank as u32;
            count += 1;
        }
        for (index, &bank) in chosen[..count].iter().enumerate() {
            let bank = bank as usize;
            if self.states[bank] as u64 == RotorFSCacheReady {
                self.ready -= 1;
            }
            self.vacate(bank);
            self.states[bank] = RotorFSCacheReserved as u8;
            self.owned[bank] = true;
            self.staged_banks[index] = bank as u32;
        }
        self.staged_count = count as u32;
        self.staged_handle = self.handle;
        self.staged_offset = offset;
        self.staged_end = offset + length;
        Some((
            Range {
                handle: self.handle,
                offset,
                length,
            },
            chosen,
            count,
        ))
    }
    /// Promotes the pre-staged successor into the active stream range once the
    /// active range has ended cleanly, releasing the finished range's ownership
    /// flags. Returns `None` if draining, waiting on a miss outside the active
    /// cache or staged range, switched to another handle, no longer
    /// speculating, or truncated past EOF.
    pub(crate) fn promote_staged(&mut self, file_size: u64) -> Option<Range> {
        if !self.producing()
            || self.staged_count == 0
            || self.discard
            || self.ahead == 0
            || self.handle != self.staged_handle
            || self.staged_end > file_size
        {
            return None;
        }
        // A foreground reader that missed on the active range's final bank
        // (published just before `port.end()` returned, before the waiter woke
        // to clear `waiting`) or directly on the staged successor must not
        // cancel the staged range it is waiting for. Decline any seek outside.
        if self.waiting
            && (self.waiting_handle != self.staged_handle
                || (!self.contains(self.waiting_offset)
                    && !(self.waiting_offset >= self.staged_offset
                        && self.waiting_offset < self.staged_end)))
        {
            return None;
        }
        for index in 0..self.stream_count as usize {
            let bank = self.stream_banks[index];
            self.owned[bank as usize] = false;
            self.release(&[bank]);
        }
        let count = self.staged_count;
        let handle = self.staged_handle;
        let offset = self.staged_offset;
        let end = self.staged_end;
        let length = end - offset;
        self.stream_banks = self.staged_banks;
        self.stream_count = count;
        self.stream_cursor = count;
        self.stream_handle = handle;
        self.stream_offset = offset;
        self.stream_end = end;
        self.stream_speculative = true;
        self.staged_banks = [0; RANGE_BANKS];
        self.staged_count = 0;
        self.staged_handle = 0;
        self.staged_offset = 0;
        self.staged_end = 0;
        crate::read_profile::record_range(true, length);
        Some(Range {
            handle,
            offset,
            length,
        })
    }
    /// Releases a pre-staged successor's reserved banks without touching the
    /// active stream range.
    pub(crate) fn abort_staged(&mut self) {
        for index in 0..self.staged_count as usize {
            let bank = self.staged_banks[index];
            self.owned[bank as usize] = false;
            self.release(&[bank]);
        }
        self.staged_banks = [0; RANGE_BANKS];
        self.staged_count = 0;
        self.staged_handle = 0;
        self.staged_offset = 0;
        self.staged_end = 0;
    }
    pub(crate) fn contains(&self, offset: u64) -> bool {
        self.find(offset).is_some()
    }
    /// Complete published coverage in the selected file, under the condition.
    /// An existing producer may publish other reserved banks. A later producer
    /// of the same file may recycle its banks behind the selected frontier;
    /// callers that copy without exclusive lane ownership must recheck through
    /// ordinary pinning.
    pub(crate) fn covers(&self, offset: u64, length: usize) -> bool {
        self.covers_file(self.handle, offset, length)
    }
    /// Coverage in any file, without selecting it or moving the read frontier.
    pub(crate) fn covers_file(&self, handle: u64, offset: u64, length: usize) -> bool {
        let Some(end) = offset.checked_add(length as u64) else {
            return false;
        };
        let mut at = offset;
        while at < end {
            let Some(bank) = self.find_in(handle, at) else {
                return false;
            };
            at = self.offsets[bank] + self.lengths[bank] as u64;
        }
        true
    }
    /// A direct batch owns one bank per entry, independently of the ordinary
    /// eight-bank contiguous range. Admission is atomic and demand-only.
    pub(crate) fn reserve_batch(
        &mut self,
        count: usize,
    ) -> Option<[u32; TLShareReadBatchMaximum as usize]> {
        if count == 0
            || count > TLShareReadBatchMaximum as usize
            || (self.in_flight && self.batches == 0)
            || self.batches >= 2
            || self.discard
        {
            return None;
        }
        self.unpin();
        let mut banks = [0; TLShareReadBatchMaximum as usize];
        let mut chosen = [false; BANKS];
        for target in banks.iter_mut().take(count) {
            let bank = (0..BANKS)
                .filter(|&bank| {
                    !chosen[bank]
                        && !self.owned[bank]
                        && matches!(
                            self.states[bank] as u64,
                            RotorFSCacheFree | RotorFSCacheReady
                        )
                })
                .min_by_key(|&bank| {
                    (
                        self.states[bank] as u64 != RotorFSCacheFree,
                        self.victim_rank(bank),
                    )
                })?;
            *target = bank as u32;
            chosen[bank] = true;
        }
        for &bank in &banks[..count] {
            let bank = bank as usize;
            if self.states[bank] as u64 == RotorFSCacheReady {
                self.ready -= 1;
            }
            self.vacate(bank);
            self.states[bank] = RotorFSCacheReserved as u8;
            self.owned[bank] = true;
        }
        self.in_flight = true;
        self.batches += 1;
        Some(banks)
    }
    /// Only after the entire direct transaction and final ACK succeed. A failed
    /// batch deliberately keeps every bank reserved/owned until QP retirement
    /// and cache restart, including banks whose initial post did not succeed.
    /// `slots` holds the batch's cells in sequence, each entry's after the
    /// one before it, and each entry's bank takes its entry's slots; a
    /// refused call takes none.
    #[cfg(test)]
    pub(crate) fn finish_batch(
        &mut self,
        entries: &[crate::protocol::ReadBatchEntry],
        banks: &[u32],
        slots: &[u16],
    ) -> bool {
        self.finish_batch_resolved(entries, banks, slots, None)
    }
    /// Same as `finish_batch`, pre-resolving each entry's cells through `port`
    /// so later cache hits skip shared-memory slot lookups and header reads.
    pub(crate) fn finish_batch_resolved(
        &mut self,
        entries: &[crate::protocol::ReadBatchEntry],
        banks: &[u32],
        slots: &[u16],
        port: Option<&crate::cells::port::Port>,
    ) -> bool {
        let cells = |entry: &protocol::ReadBatchEntry| cell::cells(u64::from(entry.length));
        if entries.len() != banks.len()
            || entries.is_empty()
            || entries.len() > TLShareReadBatchMaximum as usize
            || self.batches == 0
            || self.discard
            || banks.iter().enumerate().any(|(index, &bank)| {
                bank as usize >= BANKS
                    || banks[..index].contains(&bank)
                    || !self.owned[bank as usize]
                    || self.states[bank as usize] as u64 != RotorFSCacheReserved
            })
            || entries
                .iter()
                .any(|entry| entry.length == 0 || cells(entry) > CELLS as u64)
            || slots.len() as u64 != entries.iter().map(cells).sum::<u64>()
        {
            return false;
        }
        let mut first = 0;
        for (entry, &bank) in entries.iter().zip(banks) {
            let bank = bank as usize;
            let count = cells(entry) as usize;
            let bank_slots = &slots[first..first + count];
            self.tables[bank][..count].copy_from_slice(bank_slots);
            self.held[bank] = count as u8;
            if let Some(resolved) = resolve_bank(port, bank_slots, entry.length) {
                self.resolved_base[bank] = resolved.base;
                self.resolved_stride[bank] = resolved.stride;
                self.resolved_slots[bank] = resolved.slots;
            } else {
                self.resolved_base[bank] = ptr::null();
            }
            first += count;
            self.offsets[bank] = entry.offset;
            self.lengths[bank] = entry.length;
            self.handles[bank] = entry.handle;
            self.speculative[bank] = false;
            self.consumed_to[bank] = entry.offset;
            self.states[bank] = RotorFSCacheReady as u8;
            // Keep validated bytes held through output copies, even while a
            // successor owns other banks and a reservation of its own.
            self.owned[bank] = true;
            self.touch(bank);
            self.ready += 1;
        }
        self.batches -= 1;
        self.in_flight = self.batches != 0;
        true
    }
    /// Ends CPU ownership of validated entries. This does not touch the next
    /// transaction's reservation or its reserved receive banks.
    pub(crate) fn release_batch(&mut self, banks: &[u32]) {
        for &bank in banks {
            let bank = bank as usize;
            debug_assert!(self.owned[bank]);
            debug_assert_eq!(self.states[bank] as u64, RotorFSCacheReady);
            self.consumed_to[bank] = self.offsets[bank] + self.lengths[bank] as u64;
            if self.handles[bank] == self.handle {
                self.high_water = self.high_water.max(self.consumed_to[bank]);
            }
            self.owned[bank] = false;
        }
    }
    fn find(&self, offset: u64) -> Option<usize> {
        self.find_in(self.handle, offset)
    }
    fn find_in(&self, handle: u64, offset: u64) -> Option<usize> {
        (0..BANKS).find(|&bank| {
            matches!(
                self.states[bank] as u64,
                RotorFSCacheReady | RotorFSCacheCurrent
            ) && self.handles[bank] == handle
                && offset >= self.offsets[bank]
                && offset - self.offsets[bank] < self.lengths[bank] as u64
        })
    }
    fn touch(&mut self, bank: usize) {
        self.clock = self.clock.wrapping_add(1);
        self.ages[bank] = self.clock;
    }
    fn unpin(&mut self) {
        if self.current_ready {
            self.states[self.current as usize] = RotorFSCacheReady as u8;
            self.ready += 1;
            self.current_ready = false;
        }
    }
    pub(crate) fn prepare(&mut self, offset: u64, available: bool) -> (u32, Option<CopyView>) {
        if !available {
            self.waiting = false;
            return (RotorFSCacheUnavailable as u32, None);
        }
        if let Some(bank) = self.find(offset) {
            if self.current_ready && self.current as usize != bank {
                self.unpin();
            }
            if self.states[bank] as u64 == RotorFSCacheReady {
                self.ready -= 1;
            }
            self.states[bank] = RotorFSCacheCurrent as u8;
            self.touch(bank);
            self.current_ready = true;
            self.current = bank as u32;
            self.waiting = false;
            let resolved = !self.resolved_base[bank].is_null();
            let consumed = if self.speculative[bank] {
                self.consumed_to[bank]
                    .saturating_sub(self.offsets[bank])
                    .min(u64::from(self.lengths[bank])) as u32
            } else {
                u32::MAX
            };
            return (
                RotorFSCacheHit as u32,
                Some(CopyView {
                    offset: self.offsets[bank],
                    base: self.resolved_base[bank],
                    length: self.lengths[bank],
                    stride: if resolved {
                        self.resolved_stride[bank]
                    } else {
                        0
                    },
                    consumed,
                    slots: if resolved {
                        self.resolved_slots[bank]
                    } else {
                        self.tables[bank]
                    },
                }),
            );
        }
        self.waiting = true;
        self.waiting_handle = self.handle;
        self.waiting_offset = offset;
        self.unpin();
        (RotorFSCacheWait as u32, None)
    }
    fn release(&mut self, banks: &[u32]) {
        for bank in banks {
            if let Some(state) = self.states.get_mut(*bank as usize)
                && *state as u64 == RotorFSCacheReserved
            {
                *state = RotorFSCacheFree as u8;
            }
        }
    }
    /// `slots` holds the bank's cells in the order of its data, one each. A
    /// published bank takes them, and a draining cache returns them to the
    /// pool at once; a refused publication leaves them with the caller.
    #[cfg(test)]
    fn publish(
        &mut self,
        bank: usize,
        offset: u64,
        length: u32,
        stopped: bool,
        slots: &[u16],
    ) -> bool {
        self.publish_resolved(bank, offset, length, stopped, slots, None)
    }
    fn publish_resolved(
        &mut self,
        bank: usize,
        offset: u64,
        length: u32,
        stopped: bool,
        slots: &[u16],
        resolved: Option<ResolvedBank>,
    ) -> bool {
        if bank >= BANKS
            || slots.len() > CELLS
            || slots.len() as u64 != cell::cells(u64::from(length))
        {
            return false;
        }
        if stopped || self.states[bank] as u64 != RotorFSCacheReserved || self.ready >= BANKS as u32
        {
            self.release(&[bank as u32]);
            return false;
        }
        self.tables[bank][..slots.len()].copy_from_slice(slots);
        self.held[bank] = slots.len() as u8;
        if self.discard {
            self.vacate(bank);
            self.states[bank] = RotorFSCacheFree as u8;
            return true;
        }
        if let Some(resolved) = resolved {
            self.resolved_base[bank] = resolved.base;
            self.resolved_stride[bank] = resolved.stride;
            self.resolved_slots[bank] = resolved.slots;
        } else {
            self.resolved_base[bank] = ptr::null();
        }
        self.offsets[bank] = offset;
        self.lengths[bank] = length;
        self.handles[bank] = self.stream_handle;
        self.speculative[bank] = self.stream_speculative;
        self.consumed_to[bank] = offset;
        self.states[bank] = RotorFSCacheReady as u8;
        self.touch(bank);
        self.ready += 1;
        true
    }
    pub(crate) fn complete(&mut self) -> bool {
        self.abort_staged();
        for index in 0..self.stream_count as usize {
            let bank = self.stream_banks[index];
            self.owned[bank as usize] = false;
            self.release(&[bank]);
        }
        self.stream_count = 0;
        self.stream_cursor = 0;
        self.stream_offset = 0;
        self.stream_end = 0;
        self.in_flight = false;
        !self.waiting
    }
    pub(crate) fn drain(&mut self) {
        self.discard = true;
        for bank in 0..BANKS {
            if matches!(
                self.states[bank] as u64,
                RotorFSCacheReady | RotorFSCacheCurrent
            ) {
                self.vacate(bank);
                self.states[bank] = RotorFSCacheFree as u8;
            }
        }
        self.ready = 0;
        self.current_ready = false;
    }
}

/// # Safety
/// Live locked cache and disjoint writable bank output for count words.
pub(crate) unsafe fn reserve_banks(cache: *mut Cache, banks: *mut u32, count: u32) -> bool {
    // SAFETY: exclusive cache access under the caller's condition.
    let c = unsafe { &mut *cache };
    if banks.is_null() || count > c.stream_count - c.stream_cursor {
        return false;
    }
    // SAFETY: output is disjoint and large enough; available range is initialized.
    unsafe {
        ptr::copy_nonoverlapping(
            c.stream_banks.as_ptr().add(c.stream_cursor as usize),
            banks,
            count as usize,
        );
    }
    c.stream_cursor += count;
    true
}
/// # Safety
/// Live locked cache; disjoint initialized bank input for count <= range words.
pub(crate) unsafe fn release_banks(cache: *mut Cache, banks: *const u32, count: u32) {
    if count == 0 || count as usize > RANGE_BANKS || banks.is_null() {
        return;
    }
    // SAFETY: exclusively borrowed cache and separate bounded initialized input.
    unsafe { &mut *cache }.release(unsafe { slice::from_raw_parts(banks, count as usize) });
}
/// # Safety
/// Same cache and bank-list contract as release. No CPU copy uses these banks.
pub(crate) unsafe fn rearm_banks(cache: *mut Cache, banks: *const u32, count: u32) -> bool {
    if count == 0 || count as usize > RANGE_BANKS || banks.is_null() {
        return false;
    }
    // SAFETY: bounded, immutable input and exclusively locked cache.
    let banks = unsafe { slice::from_raw_parts(banks, count as usize) };
    // SAFETY: no other cache access overlaps the caller's condition.
    let c = unsafe { &mut *cache };
    if banks.iter().any(|&b| {
        b as usize >= BANKS
            || !c.owned[b as usize]
            || !matches!(
                c.states[b as usize] as u64,
                RotorFSCacheFree | RotorFSCacheReserved
            )
    }) {
        return false;
    }
    for bank in banks {
        c.states[*bank as usize] = RotorFSCacheReserved as u8;
    }
    true
}
/// # Safety
/// Live locked cache; completed initialized bank has no remaining DMA writer.
/// `slots` are the caller's, from the cache's pool, and hold the bank's
/// cells in the order of its data.
#[cfg(test)]
pub(crate) unsafe fn publish_bank(
    cache: *mut Cache,
    bank: u32,
    offset: u64,
    length: u32,
    stopped: bool,
    slots: &[u16],
) -> bool {
    // SAFETY: exclusive cache transition; no payload reference is created.
    unsafe { &mut *cache }.publish_resolved(bank as usize, offset, length, stopped, slots, None)
}
/// # Safety
/// Live locked cache; completed initialized bank has no remaining DMA writer.
/// `slots` are the caller's, from the cache's pool, and `resolved`, if given,
/// was produced by `resolve_bank` from the lane's live `Port` for these exact
/// `slots` and `length`.
pub(crate) unsafe fn publish_bank_resolved(
    cache: *mut Cache,
    bank: u32,
    offset: u64,
    length: u32,
    stopped: bool,
    slots: &[u16],
    resolved: Option<ResolvedBank>,
) -> bool {
    // SAFETY: exclusive cache transition; no payload reference is created.
    unsafe { &mut *cache }.publish_resolved(bank as usize, offset, length, stopped, slots, resolved)
}
/// # Safety
/// Live cache under the worker condition; no borrow crosses a callback.
pub(crate) unsafe fn read_progress(cache: *mut Cache, end: u64) {
    // SAFETY: exclusive frontier update after a serialized foreground copy.
    let c = unsafe { &mut *cache };
    c.high_water = c.high_water.max(end);
}
/// # Safety
/// Condition held after copying from the current pinned bank. Counts a byte at
/// most once; skipped prefixes are conservatively never credited later.
pub(crate) unsafe fn consumed(cache: *mut Cache, offset: u64, length: usize) -> u64 {
    // SAFETY: exclusive current-bank accounting under the stream condition.
    let c = unsafe { &mut *cache };
    let bank = c.current as usize;
    if !c.current_ready || !c.speculative[bank] {
        return 0;
    }
    let end = offset + length as u64;
    let fresh = end.saturating_sub(offset.max(c.consumed_to[bank]));
    c.consumed_to[bank] = c.consumed_to[bank].max(end);
    fresh
}

/// Copies `length` bytes of the pinned bank from file offset `offset`, one
/// cell at a time: each cell's payload follows its header, with the length
/// that header names. A lane on an Agent's link reads each cell where its
/// `port` says the Agent handed it over, in the link's slab (region.rs,
/// "Handing a cell over"), and the slab here only bounds the bank's slots.
/// With no port a cell is in its slot of the slab.
///
/// # Safety
/// Live immutable copy view and pinned bank; writable
/// disjoint output. Other banks' slots may have writers, so never borrow the
/// full slab.
#[allow(clippy::too_many_arguments)]
pub(crate) unsafe fn copy_bytes(
    view: *const CopyView,
    port: Option<&crate::cells::port::Port>,
    slab: *const u8,
    slab_bytes: usize,
    slot_bytes: u32,
    offset: u64,
    destination: *mut u8,
    length: usize,
) -> bool {
    // SAFETY: caller supplies an aligned live view or null.
    let Some(view) = (unsafe { view.as_ref() }) else {
        return false;
    };
    if !view.base.is_null() {
        if port.is_none()
            || destination.is_null()
            || (view.stride as u64) < protocol::TLShareCellBytes as u64
            || view.length as u64 > BANK_BYTES
            || offset < view.offset
            || offset - view.offset > view.length as u64
            || length as u64 > view.length as u64 - (offset - view.offset)
        {
            return false;
        }
        if length == 0 {
            return true;
        }
        const CELL_PAYLOAD: usize = PAYLOAD as usize;
        const CELL_MASK: usize = CELL_PAYLOAD - 1;
        let stride = view.stride as usize;
        let bank_len = view.length as usize;
        let relative = (offset - view.offset) as usize;
        let end = relative + length;
        let full_end = bank_len & !CELL_MASK;
        // SAFETY: `view.base` points to the lowest resolved cell in `port`'s
        // live read-only link slab, and `HEADER < TLShareCellBytes <= stride`.
        let payload_base = unsafe { view.base.add(HEADER) };
        if (relative | length) & CELL_MASK == 0 && end <= full_end {
            let first = relative / CELL_PAYLOAD;
            let count = length / CELL_PAYLOAD;
            let mut dst = destination;
            for &slot in &view.slots[first..first + count] {
                // SAFETY: `first + count <= full_end / CELL_PAYLOAD <= CELLS`,
                // every slot in `0..cells(view.length)` was validated by
                // `resolve_bank` with full 64 KiB payload against `port`'s live
                // read-only link slab, and `dst..dst + CELL_PAYLOAD` lies in
                // the caller's disjoint writable `length`-byte output.
                unsafe {
                    ptr::copy_nonoverlapping(
                        payload_base.add(slot as usize * stride),
                        dst,
                        CELL_PAYLOAD,
                    );
                    dst = dst.add(CELL_PAYLOAD);
                }
            }
            return true;
        }
        let first = relative / CELL_PAYLOAD;
        let last = (end - 1) / CELL_PAYLOAD + 1;
        let mut within = relative & CELL_MASK;
        let mut copied = 0;
        for (step, &slot) in view.slots[first..last].iter().enumerate() {
            let cell_index = first + step;
            let cell_bytes = (bank_len - cell_index * CELL_PAYLOAD).min(CELL_PAYLOAD);
            let slot_offset = slot as usize * stride;
            let remaining = length - copied;
            let count = if cell_bytes == CELL_PAYLOAD {
                // Full 64 KiB cell: payload length was verified at publication.
                remaining.min(CELL_PAYLOAD - within)
            } else {
                // Partial trailing cell: re-verify header payload length before
                // copying.
                // SAFETY: `slot` was validated by `resolve_bank` against
                // `port`'s live read-only link slab.
                let cell = unsafe { view.base.add(slot_offset) };
                // SAFETY: `cell` points to a validated slot in the live slab.
                let header = unsafe { slice::from_raw_parts(cell, HEADER) };
                let payload = u32_at(header, PAYLOAD_BYTES_AT);
                if payload as usize != cell_bytes {
                    return false;
                }
                remaining
            };
            // SAFETY: `HEADER + within + count <= TLShareCellBytes <= stride`
            // and `copied + count <= length` into a disjoint writable output.
            unsafe {
                ptr::copy_nonoverlapping(
                    payload_base.add(slot_offset + within),
                    destination.add(copied),
                    count,
                );
            }
            copied += count;
            within = 0;
        }
        return true;
    }
    if slab.is_null()
        || destination.is_null()
        || slab_bytes > isize::MAX as usize
        || (slot_bytes as u64) < protocol::TLShareCellBytes as u64
        || view.length as u64 > BANK_BYTES
        || view.slots[..cell::cells(u64::from(view.length)) as usize]
            .iter()
            .any(|&slot| slot as usize >= slab_bytes / slot_bytes as usize)
        || offset < view.offset
        || offset - view.offset > view.length as u64
        || length as u64 > view.length as u64 - (offset - view.offset)
    {
        return false;
    }
    let mut relative = offset - view.offset;
    let mut copied = 0;
    while copied < length {
        let index = relative / PAYLOAD;
        let within = (relative % PAYLOAD) as usize;
        let slot = view.slots[index as usize];
        let cell = match port {
            // A slot the Agent handed no cell for is not a bank's.
            Some(port) => match port.cell(slot) {
                Some(cell) => cell,
                None => return false,
            },
            // SAFETY: the view's slots were held within the slab above.
            None => unsafe { slab.add(slot as usize * slot_bytes as usize) },
        };
        // SAFETY: only this pinned cell's initialized header is borrowed,
        // never another bank's.
        let header = unsafe { slice::from_raw_parts(cell, HEADER) };
        let payload = u32_at(header, PAYLOAD_BYTES_AT);
        if payload as u64 > PAYLOAD || payload as usize <= within {
            return false;
        }
        let count = (length - copied).min(payload as usize - within);
        // SAFETY: initialized payload in the pinned slot and disjoint writable
        // caller destination. No reference or pointer survives this operation.
        unsafe {
            ptr::copy_nonoverlapping(cell.add(HEADER + within), destination.add(copied), count);
        }
        copied += count;
        relative += count as u64;
    }
    true
}

#[cfg(test)]
#[path = "cache_tests.rs"]
mod tests;
