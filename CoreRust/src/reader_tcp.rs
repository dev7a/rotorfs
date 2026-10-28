//! One bounded, verified TCP read-ahead range. The reader's existing operation
//! monitor owns this cache; no producer or additional response consumer exists.

use std::{ffi::c_int, ptr};

const MAXIMUM: usize = 8 * 1024 * 1024;

#[derive(Clone, Copy)]
struct Range {
    handle: u64,
    offset: u64,
    credited: u64,
}

#[derive(Default)]
pub(super) struct Cache {
    bytes: Vec<u8>,
    ready: Option<Range>,
    bypassed: usize,
}

impl Cache {
    /// Never enlarge a demand beyond the known EOF or allocate for large reads.
    pub(super) fn refill_length(offset: u64, length: usize, size: u64, ahead: u64) -> usize {
        if length == 0 || length >= MAXIMUM || ahead == 0 {
            return length;
        }
        (length as u64)
            .saturating_add(ahead)
            .min(MAXIMUM as u64)
            .min(size.saturating_sub(offset)) as usize
    }

    pub(super) fn invalidate(&mut self) {
        self.ready = None;
        self.bypassed = 0;
    }

    /// Competing demand goes direct while this range's unread tail progresses.
    /// An abandoned range loses protection after one cache budget of bypasses.
    pub(super) fn admit_refill(&mut self, demand: usize) -> bool {
        let Some(range) = self.ready else {
            return true;
        };
        if range.credited >= range.offset + self.bytes.len() as u64 || self.bypassed == MAXIMUM {
            return true;
        }
        self.bypassed = self.bypassed.saturating_add(demand).min(MAXIMUM);
        false
    }

    pub(super) fn forget(&mut self, handle: u64) {
        if self.ready.is_some_and(|range| range.handle == handle) {
            *self = Self::default();
        }
    }

    /// Invalidate before borrowing storage to the synchronous wire transaction.
    pub(super) fn prepare(&mut self, length: usize) -> Result<*mut u8, c_int> {
        self.invalidate();
        if length == 0 || length > MAXIMUM {
            return Err(libc::EINVAL);
        }
        if self.bytes.capacity() == 0 {
            self.bytes
                .try_reserve_exact(MAXIMUM)
                .map_err(|_| libc::ENOMEM)?;
        }
        self.bytes.resize(length, 0);
        Ok(self.bytes.as_mut_ptr())
    }

    /// The complete response and all payload frames passed validation.
    pub(super) fn publish(&mut self, handle: u64, offset: u64, demand: usize, validated: usize) {
        debug_assert!(demand <= validated && validated <= self.bytes.len());
        self.bytes.truncate(validated);
        self.ready = Some(Range {
            handle,
            offset,
            credited: offset + demand as u64,
        });
    }

    /// Caller lends an exclusively writable destination disjoint from the cache.
    /// No bytes are exposed unless this whole demand is in the verified range.
    pub(super) unsafe fn copy(
        &mut self,
        handle: u64,
        offset: u64,
        destination: *mut u8,
        length: usize,
    ) -> Option<u64> {
        let range = self.ready.as_mut()?;
        let start = offset.checked_sub(range.offset)? as usize;
        if range.handle != handle
            || length == 0
            || start > self.bytes.len()
            || length > self.bytes.len() - start
        {
            return None;
        }
        // SAFETY: full initialized source range validated above; caller lends
        // a disjoint writable destination for exactly length bytes.
        unsafe { ptr::copy_nonoverlapping(self.bytes.as_ptr().add(start), destination, length) };
        let end = offset + length as u64;
        let consumed = end.saturating_sub(offset.max(range.credited));
        range.credited = range.credited.max(end);
        if consumed != 0 {
            self.bypassed = 0;
        }
        Some(consumed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ranges_are_bounded_by_budget_eof_and_actual_demand() {
        let mib = 1024 * 1024;
        assert_eq!(Cache::refill_length(0, mib, 100 * mib as u64, 0), mib);
        assert_eq!(
            Cache::refill_length(0, mib, 100 * mib as u64, 48 * mib as u64),
            MAXIMUM
        );
        assert_eq!(
            Cache::refill_length(5, mib, 2 * mib as u64 + 5, u64::MAX),
            2 * mib
        );
        assert_eq!(
            Cache::refill_length(0, 16 * mib, 100 * mib as u64, 48 * mib as u64),
            16 * mib
        );
        assert_eq!(Cache::refill_length(9, 0, 9, mib as u64), 0);
    }

    #[test]
    fn only_published_file_ranges_copy_and_speculation_is_credited_once() {
        let mut cache = Cache::default();
        let storage = cache.prepare(32).unwrap();
        // SAFETY: prepare exclusively lends an initialized 32-byte allocation.
        unsafe { std::slice::from_raw_parts_mut(storage, 32).copy_from_slice(&[7; 32]) };
        let mut out = [0; 10];
        let copy = |cache: &mut Cache, handle, offset, out: &mut [u8; 10]| {
            // SAFETY: independent exclusive 10-byte output remains live for copy.
            unsafe { cache.copy(handle, offset, out.as_mut_ptr(), 10) }
        };
        assert_eq!(copy(&mut cache, 1, 100, &mut out), None);
        cache.publish(1, 100, 10, 32);
        assert_eq!(copy(&mut cache, 2, 100, &mut out), None);
        assert_eq!(copy(&mut cache, 1, 99, &mut out), None);
        assert_eq!(copy(&mut cache, 1, 123, &mut out), None);
        assert_eq!(copy(&mut cache, 1, 100, &mut out), Some(0));
        assert_eq!(out, [7; 10]);
        assert_eq!(copy(&mut cache, 1, 115, &mut out), Some(10));
        assert_eq!(copy(&mut cache, 1, 105, &mut out), Some(0));
        assert_eq!(copy(&mut cache, 1, 120, &mut out), Some(5));
        cache.forget(2);
        assert_eq!(copy(&mut cache, 1, 100, &mut out), Some(0));
        cache.forget(1);
        assert_eq!(copy(&mut cache, 1, 100, &mut out), None);
        assert_eq!(cache.bytes.capacity(), 0);
        cache.prepare(32).unwrap();
        cache.publish(1, 100, 10, 20);
        assert_eq!(copy(&mut cache, 1, 111, &mut out), None);
        assert_eq!(copy(&mut cache, 1, 110, &mut out), Some(10));
        cache.prepare(32).unwrap(); // A failed refill can never publish the old range.
        assert_eq!(copy(&mut cache, 1, 100, &mut out), None);
        assert_eq!(cache.bytes.capacity(), MAXIMUM);
    }

    #[test]
    fn unread_ranges_progress_or_yield_after_bounded_competing_demand() {
        let mut cache = Cache::default();
        cache.prepare(32).unwrap();
        cache.publish(1, 100, 10, 32);
        assert!(!cache.admit_refill(MAXIMUM - 1));
        let mut out = [0; 32];
        // SAFETY: initialized published source and independent writable output.
        assert_eq!(unsafe { cache.copy(1, 100, out.as_mut_ptr(), 10) }, Some(0));
        assert_eq!(cache.bypassed, MAXIMUM - 1); // Repeated demand is not progress.
        assert!(!cache.admit_refill(usize::MAX));
        assert_eq!(cache.bypassed, MAXIMUM); // Byte accounting cannot overflow.
        assert!(cache.admit_refill(1)); // An abandoned range cannot monopolize storage.

        // SAFETY: the new byte is inside the same published range.
        assert_eq!(unsafe { cache.copy(1, 110, out.as_mut_ptr(), 1) }, Some(1));
        assert_eq!(cache.bypassed, 0);
        assert!(!cache.admit_refill(1));
        // SAFETY: the remaining tail and output both contain 21 bytes.
        let copied = unsafe { cache.copy(1, 111, out.as_mut_ptr(), 21) };
        assert_eq!(copied, Some(21));
        assert!(cache.admit_refill(1)); // Consumed tails need no protection.

        cache.prepare(32).unwrap();
        cache.publish(1, 100, 10, 32);
        assert!(!cache.admit_refill(MAXIMUM));
        cache.forget(2);
        assert_eq!(cache.bypassed, MAXIMUM); // Unrelated retirement changes nothing.
        cache.forget(1);
        assert_eq!(cache.bypassed, 0);
        assert_eq!(cache.bytes.capacity(), 0);
        cache.prepare(32).unwrap();
        cache.publish(1, 100, 10, 32);
        assert!(!cache.admit_refill(MAXIMUM));
        cache.invalidate();
        assert_eq!(cache.bypassed, 0);
        assert!(cache.admit_refill(1));
    }
}
