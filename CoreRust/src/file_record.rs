//! Mutable file state, independently owned by each native record's ARC lifetime.
//! The volume condition serializes all reads/writes. No reference into this
//! allocation may survive a wait, I/O call, or reentrant callback.
use crate::{namespace::Facts, volume::Failure};
use std::sync::Arc;

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Data {
    pub(crate) facts: Facts,
    pub(crate) observed: u64,
    pub(crate) handle: u64,
    pub(crate) revocation: u64,
    pub(crate) writable: bool,
}

core_layout! {
    RotorFSFileRecordData(Data): size 104, align 8 {
        facts: 0,
        observed: 72,
        handle: 80,
        revocation: 88,
        writable: 96,
    }
}

#[derive(Default)]
pub struct Record {
    pub(crate) data: Data,
    /// The failure this file holds until an operation reports it: the very
    /// value the volume's ledger holds, which identifies it there.
    failure: Option<Arc<Failure>>,
    /// Bytes or a truncation went to the server through one of this file's
    /// handles, and no Synchronize of the file has succeeded since. Until
    /// one does, that data may not be on the server's disk.
    pub(crate) unsynchronized: bool,
    /// FSKit opened or upgraded this item for writing and has not closed it
    /// yet. Kept across session reset (`reset_file`) on resume, handover, or
    /// faster-link upgrade so read-ahead hints stay suppressed while a local
    /// process still holds a writable descriptor or write-back cache coherency.
    pub(crate) write_open: bool,
}
impl Record {
    pub(crate) fn failure(&self) -> Option<Arc<Failure>> {
        self.failure.clone()
    }
    pub(crate) fn set_failure(&mut self, failure: Option<Arc<Failure>>) {
        self.failure = failure;
    }
}
#[unsafe(no_mangle)]
pub extern "C" fn RotorFSFileRecordCreate() -> *mut Record {
    Box::into_raw(Box::default())
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSFileRecordDestroy(record: *mut Record) {
    if !record.is_null() {
        // SAFETY: unique owner destroys once after all borrowed access quiesces.
        drop(unsafe { Box::from_raw(record) });
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSFileRecordRead(record: *const Record) -> Data {
    // SAFETY: caller serializes access and lends a live record until return.
    unsafe { (*record).data }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSFileRecordSetFacts(record: *mut Record, facts: Facts) {
    // SAFETY: caller holds the volume condition or exclusive initialization.
    unsafe { (*record).data.facts = facts };
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSFileRecordSetObserved(record: *mut Record, observed: u64) {
    // SAFETY: caller holds the volume condition.
    unsafe { (*record).data.observed = observed };
}
/// The errno of the failure the record holds, 0 for none.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSFileRecordFailure(record: *const Record) -> i32 {
    // SAFETY: caller holds the volume condition and lends a live record.
    unsafe { &*record }.failure.as_ref().map_or(0, |f| f.code())
}

#[cfg(test)]
#[path = "file_record_tests.rs"]
mod tests;
