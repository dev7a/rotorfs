//! Per-reader handle bounds, allocation deltas and request sequencing. A Rust
//! mutex protects values shared by metadata and data operations. Atomic lifetime
//! counters are sampled outside it. No ledger borrow spans callbacks, I/O or waits.
use super::{Counters, Response};
use std::{
    collections::HashMap,
    sync::{
        Mutex,
        atomic::{AtomicU64, Ordering},
    },
};
#[derive(Clone, Copy, Default)]
pub(super) struct Handle {
    pub size: u64,
    pub allocated: u64,
    pub has_size: bool,
    pub has_allocation: bool,
}
pub(super) struct Partial {
    pub charge: u64,
    pub prefix: u64,
    pub attributes: bool,
}
#[derive(Default)]
struct Ledger {
    handles: HashMap<u64, Handle>,
}
pub(super) struct Accounting {
    ledger: Mutex<Ledger>,
    next: AtomicU64,
    committed: AtomicU64,
    released: AtomicU64,
}
impl Default for Accounting {
    fn default() -> Self {
        Self {
            ledger: Mutex::new(Ledger::default()),
            next: AtomicU64::new(1),
            committed: AtomicU64::new(0),
            released: AtomicU64::new(0),
        }
    }
}
impl Accounting {
    // The ledger mutex permits independent metadata and data transactions.
    // Closures are bounded, invoke no foreign code, and return only owned values.
    unsafe fn ledger<T>(&self, call: impl FnOnce(&mut Ledger) -> T) -> T {
        // The mutex guard ends before returning any copied or owned result.
        call(&mut self.ledger.lock().unwrap())
    }
    pub fn next(&self) -> u64 {
        self.next.fetch_add(1, Ordering::Relaxed)
    }
    pub fn add(&self, charge: u64) {
        self.committed.fetch_add(charge, Ordering::SeqCst);
    }
    pub fn committed(&self) -> u64 {
        self.committed.load(Ordering::SeqCst)
    }
    pub fn released(&self) -> u64 {
        self.released.load(Ordering::SeqCst)
    }
    pub fn release(&self, before: u64, after: u64) {
        self.released
            .fetch_add(before.saturating_sub(after), Ordering::SeqCst);
    }
    pub unsafe fn reset(&self) {
        // SAFETY: reset follows worker quiescence under the operation monitor.
        unsafe { self.ledger(|l| l.handles.clear()) };
        self.next.store(1, Ordering::Relaxed);
    }
    pub unsafe fn get(&self, handle: u64) -> Handle {
        // SAFETY: ledger mutex protects this value-only snapshot.
        unsafe { self.ledger(|l| l.handles.get(&handle).copied().unwrap_or_default()) }
    }
    pub unsafe fn remember(&self, handle: u64, size: u64, allocated: u64) {
        // SAFETY: serialized ledger mutation with no callbacks.
        unsafe {
            self.ledger(|l| {
                l.handles.insert(
                    handle,
                    Handle {
                        size,
                        allocated,
                        has_size: true,
                        has_allocation: true,
                    },
                );
            })
        };
    }
    pub unsafe fn set_size(&self, handle: u64, size: u64) {
        // SAFETY: serialized ledger mutation with no callbacks.
        unsafe {
            self.ledger(|l| {
                let known = l.handles.entry(handle).or_default();
                known.size = size;
                known.has_size = true;
            })
        };
    }
    pub unsafe fn copy_size(&self, destination: &Self, handle: u64) {
        // SAFETY: both ledgers serialized, possibly the same owner. Copy first,
        // end the source borrow, then mutate destination, preserving allocation.
        let value = unsafe { self.get(handle) };
        // SAFETY: source borrow ended; destination remains serialized.
        unsafe {
            destination.ledger(|l| {
                let known = l.handles.entry(handle).or_default();
                known.size = value.size;
                known.has_size = value.has_size;
            })
        };
    }
    pub unsafe fn forget(&self, handle: u64) {
        // SAFETY: serialized ledger; records contain values only.
        unsafe {
            self.ledger(|l| {
                l.handles.remove(&handle);
            })
        };
    }
    /// The lifetime counters a StatFS reports.
    pub fn sample(&self) -> Counters {
        Counters {
            committed: self.committed(),
            released: self.released(),
        }
    }
    pub unsafe fn charge(&self, handle: u64, response: &Response, fallback: u64) -> u64 {
        let (allocated, size) = (response.u64(56), response.u64(48));
        // SAFETY: serialized bounded ledger mutation, without callbacks.
        let charge = unsafe {
            self.ledger(|l| {
                let known = l.handles.entry(handle).or_default();
                let reported = allocated != 0 || size == 0;
                let charge = if known.has_allocation && reported {
                    allocated.saturating_sub(known.allocated)
                } else {
                    fallback
                };
                if reported {
                    known.allocated = allocated;
                    known.has_allocation = true;
                }
                charge
            })
        };
        self.add(charge);
        charge
    }
    /// A write into `extents` that the server answered with an error after
    /// committing the response's transferred bytes, a prefix of its data.
    pub unsafe fn partial(
        &self,
        handle: u64,
        extents: &[crate::protocol::WriteExtent],
        response: &Response,
        fallback: u64,
        parallel: bool,
    ) -> Partial {
        let prefix = response.transferred();
        if parallel {
            return Partial {
                charge: 0,
                prefix,
                attributes: false,
            };
        }
        if response.u32(12) == 0 {
            let charge = if prefix > 0 { fallback } else { 0 };
            // SAFETY: serialized ledger; no callback or escaping reference.
            unsafe {
                self.ledger(|l| {
                    let known = l.handles.entry(handle).or_default();
                    let end = crate::protocol::write_extents_reach(extents, prefix);
                    if prefix > 0 && end > known.size {
                        known.size = end;
                        known.has_size = true;
                    }
                    if known.has_allocation && charge > 0 {
                        known.allocated = known.allocated.wrapping_add(charge);
                    }
                })
            };
            self.add(charge);
            return Partial {
                charge,
                prefix,
                attributes: false,
            };
        }
        // SAFETY: monitor protects both operations; no nested ledger borrow.
        unsafe { self.set_size(handle, response.u64(48)) };
        let charge = if prefix > 0 {
            // SAFETY: prior mutation ended; same serialized owner and response.
            unsafe { self.charge(handle, response, 0) }
        } else {
            0
        };
        Partial {
            charge,
            prefix,
            attributes: true,
        }
    }
    pub unsafe fn reconcile(
        &self,
        handle: u64,
        before: Handle,
        response: &Response,
        fallback: u64,
    ) -> u64 {
        // SAFETY: all parallel writes joined; monitor protects restored snapshot.
        unsafe {
            self.ledger(|l| {
                let known = l.handles.entry(handle).or_default();
                known.allocated = before.allocated;
                known.has_allocation = before.has_allocation;
                known.size = response.u64(48);
                known.has_size = true;
            })
        };
        // SAFETY: preceding borrow ended, same serialized operation.
        unsafe { self.charge(handle, response, fallback) }
    }
}
#[cfg(test)]
#[path = "reader_accounting_tests.rs"]
mod tests;
