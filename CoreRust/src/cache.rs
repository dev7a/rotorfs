//! Cache ownership and scheduling policy. The Rust worker owns its cache;
//! native condition primitives serialize these transitions and bank adapters.
// Cache policy and state are internal.
#![allow(non_upper_case_globals)]
use crate::frame::DataHeader;
use crate::protocol::{
    self, TLRangeDepth, TLRangePayloadBytes, TLShareMaximumReadBytes, TLShareReadBatchMaximum,
};
use std::{ffi::c_int, ptr, slice};

// The reader's memory budgets; they do not change wire message or queue
// geometry. Each bank holds three 1 MiB payloads: 144 MiB per lane keeps full
// 48 MiB read-ahead windows for up to three streams, or a batch and the
// successor requested behind it, beside recent history. The volume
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
/// and four; up to three keep the full 48 MiB policy window. The floor is one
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
    stream_speculative: bool,
    handle: u64,
    ahead: u64,
    high_water: u64,
    ready: u32,
    current: u32,
    discard: bool,
    pub(crate) in_flight: bool,
    /// Reserved batch transactions: the lane's current one and at most one
    /// successor requested behind it. in_flight holds while any remains.
    batches: u8,
    waiting: bool,
    current_ready: bool,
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
            stream_speculative: false,
            handle: 0,
            ahead: 0,
            high_water: 0,
            ready: 0,
            current: 0,
            discard: false,
            in_flight: false,
            batches: 0,
            waiting: false,
            current_ready: false,
        }
    }
}
#[derive(Default, Clone, Copy)]
pub struct Range {
    pub(crate) handle: u64,
    pub(crate) offset: u64,
    pub(crate) length: u64,
}
#[derive(Clone, Copy)]
pub struct CopyView {
    pub(crate) offset: u64,
    pub(crate) length: u32,
    pub(crate) bank: u32,
}
impl Cache {
    pub(crate) fn select(&mut self, handle: u64, offset: u64, ahead: u64) {
        if self.handle != handle {
            self.unpin();
            self.handle = handle;
        }
        self.high_water = offset;
        self.ahead = ahead.min(2 * RANGE_BYTES);
    }
    /// An ordinary stream range, not a batch, owns the lane's CQ.
    pub(crate) fn producing(&self) -> bool {
        self.in_flight && self.batches == 0
    }
    pub(crate) fn speculates(&self) -> bool {
        self.ahead != 0
    }
    /// Read-ahead its stream has not read through yet.
    /// Files other than the selected one that hold unread read-ahead here.
    pub(crate) fn window_owners(&self, owners: &mut Vec<u64>) {
        for bank in 0..BANKS {
            let handle = self.handles[bank];
            if handle != self.handle
                && self.states[bank] as u64 == RotorFSCacheReady
                && self.unread(bank)
                && !owners.contains(&handle)
            {
                owners.push(handle);
            }
        }
    }
    fn unread(&self, bank: usize) -> bool {
        self.speculative[bank]
            && self.consumed_to[bank] < self.offsets[bank] + self.lengths[bank] as u64
    }
    /// Demand and batch fills recycle consumed history and demand data before
    /// recent read-ahead that its stream has not reached yet: another file's
    /// batch must not evict the front of a 48 MiB window. Protection lapses 96
    /// touches (publications, batch entries, foreground hits) after
    /// publication, so an abandoned window falls back to age order. Read-ahead
    /// never takes another file's unread banks, lapsed or not. Oldest first
    /// within each class.
    fn victim_rank(&self, bank: usize) -> (bool, u64) {
        let recent =
            self.unread(bank) && self.clock.wrapping_sub(self.ages[bank]) < 2 * BANKS as u64;
        (recent, self.ages[bank])
    }
    pub(crate) fn reset(&mut self) {
        let clock = self.clock;
        *self = Self::default();
        self.clock = clock;
    }
    /// The caller excludes foreground reads of this handle. Other handles may
    /// still copy their pinned banks. Never free a bank owned by any DMA job;
    /// a matching admitted stream must be joined, then this operation repeated.
    pub(crate) fn retire_handle(&mut self, handle: u64) -> bool {
        if self.handle == handle {
            self.ahead = 0;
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
            self.states[bank] = RotorFSCacheFree as u8;
            self.handles[bank] = 0;
            self.lengths[bank] = 0;
        }
        self.in_flight && self.stream_count != 0 && self.stream_handle == handle
    }
    pub(crate) fn begin(
        &mut self,
        file_size: u64,
        mut offset: u64,
        mut desired: u64,
        mode: u32,
    ) -> Range {
        let prefetch = match mode as u64 {
            RotorFSCacheExplicitDemand => false,
            RotorFSCacheExplicitPrefetch => true,
            RotorFSCacheDemand => false,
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
        if self.in_flight || self.discard || offset >= file_size {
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
        if length == 0 {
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
                    && self.offsets[bank] - self.high_water >= 2 * RANGE_BYTES;
                let reusable = if self.handles[bank] == self.handle {
                    old_history || future
                } else {
                    !self.unread(bank)
                };
                if prefetch && !reusable {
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
            self.states[bank] = RotorFSCacheReserved as u8;
            self.owned[bank] = true;
            self.stream_banks[index] = bank as u32;
        }
        self.stream_count = count as u32;
        self.stream_cursor = 0;
        self.in_flight = true;
        self.stream_handle = self.handle;
        self.stream_speculative = prefetch;
        crate::read_profile::record_range(prefetch, length);
        Range {
            handle: self.handle,
            offset,
            length,
        }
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
    pub(crate) fn finish_batch(
        &mut self,
        entries: &[crate::protocol::ReadBatchEntry],
        banks: &[u32],
    ) -> bool {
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
        {
            return false;
        }
        for (entry, &bank) in entries.iter().zip(banks) {
            let bank = bank as usize;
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
            return (
                RotorFSCacheHit as u32,
                Some(CopyView {
                    offset: self.offsets[bank],
                    length: self.lengths[bank],
                    bank: bank as u32,
                }),
            );
        }
        self.waiting = true;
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
    fn publish(&mut self, bank: usize, offset: u64, length: u32, stopped: bool) -> bool {
        if bank >= BANKS {
            return false;
        }
        if stopped || self.states[bank] as u64 != RotorFSCacheReserved || self.ready >= BANKS as u32
        {
            self.release(&[bank as u32]);
            return false;
        }
        if self.discard {
            self.states[bank] = RotorFSCacheFree as u8;
            return true;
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
        for index in 0..self.stream_count as usize {
            let bank = self.stream_banks[index];
            self.owned[bank as usize] = false;
            self.release(&[bank]);
        }
        self.stream_count = 0;
        self.stream_cursor = 0;
        self.in_flight = false;
        !self.waiting
    }
    pub(crate) fn drain(&mut self) {
        self.discard = true;
        for state in &mut self.states {
            if matches!(*state as u64, RotorFSCacheReady | RotorFSCacheCurrent) {
                *state = RotorFSCacheFree as u8;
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
pub(crate) unsafe fn publish_bank(
    cache: *mut Cache,
    bank: u32,
    offset: u64,
    length: u32,
    stopped: bool,
) -> bool {
    // SAFETY: exclusive cache transition; no payload reference is created.
    unsafe { &mut *cache }.publish(bank as usize, offset, length, stopped)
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

/// # Safety
/// Live immutable copy view and pinned bank; writable
/// disjoint output. Other banks may have writers, so never borrow the full slab.
pub(crate) unsafe fn copy_bytes(
    view: *const CopyView,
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
    let bank_bytes = slot_bytes as usize * TLRangeDepth as usize;
    if slab.is_null()
        || destination.is_null()
        || slab_bytes > isize::MAX as usize
        || (slot_bytes as u64)
            < size_of::<protocol::TLShareDataHeader>() as u64 + TLRangePayloadBytes as u64
        || view.bank as usize >= slab_bytes / bank_bytes
        || view.length as u64 > BANK_BYTES
        || offset < view.offset
        || offset - view.offset > view.length as u64
        || length as u64 > view.length as u64 - (offset - view.offset)
    {
        return false;
    }
    let mut relative = offset - view.offset;
    let mut copied = 0;
    while copied < length {
        let index = relative / TLRangePayloadBytes as u64;
        let within = (relative % TLRangePayloadBytes as u64) as usize;
        let at = view.bank as usize * bank_bytes + index as usize * slot_bytes as usize;
        // SAFETY: only this pinned slot's initialized header is borrowed, never
        // another bank. Bank/range geometry above bounds every pointer offset.
        let header = DataHeader::decode(unsafe {
            slice::from_raw_parts(slab.add(at), size_of::<protocol::TLShareDataHeader>())
        })
        .unwrap();
        if header.length as u64 > TLRangePayloadBytes as u64 || header.length as usize <= within {
            return false;
        }
        let count = (length - copied).min(header.length as usize - within);
        // SAFETY: initialized payload in the pinned slot and disjoint writable
        // caller destination. No reference or pointer survives this operation.
        unsafe {
            ptr::copy_nonoverlapping(
                slab.add(at + size_of::<protocol::TLShareDataHeader>() + within),
                destination.add(copied),
                count,
            );
        }
        copied += count;
        relative += count as u64;
    }
    true
}

#[cfg(test)]
#[path = "cache_tests.rs"]
mod tests;
