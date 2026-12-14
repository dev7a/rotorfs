//! A switch the user flips in the App's Settings, as the core sees it: a
//! server lane's (RotorFSFastReadsPreference in
//! Service/RotorFSServiceProtocol.swift, which the host's fastReads callback
//! reads), read as an idle lane takes a read; a read-ahead worker's
//! (RotorFSReadAheadPreference, which `kernel_advice`'s `read_ahead`
//! callback reads), read on each wait wakeup and during active scans; or a
//! volume's: its small-reads switch (RotorFSSmallReadsPreference, which the
//! extension's smallReads reads), read as a read drain starts, and its
//! folder-updates switch (RotorFSFolderUpdatesPreference, which the
//! extension's followChanges reads), read at a miss and at each folder-change
//! tick, and its removals switch (RotorFSRemovalsPreference, which the
//! extension's followRemovals reads), read at each folder-change tick and as
//! an operation ends while no tick is due. Each is read through native at
//! most once a second, so a change applies from the next such read after that
//! second without a preference read for each.

use std::ffi::c_void;

/// One reader's view of the switch: the value it read last, and when.
pub(crate) struct Setting {
    read: unsafe extern "C" fn(*mut c_void) -> bool,
    /// What `read` is called with.
    native: *mut c_void,
    /// When it was last read, on the reader's monotonic clock in seconds,
    /// and the value read then.
    last: Option<(f64, bool)>,
}

impl Setting {
    pub(crate) fn new(
        read: unsafe extern "C" fn(*mut c_void) -> bool,
        native: *mut c_void,
    ) -> Self {
        Self {
            read,
            native,
            last: None,
        }
    }

    /// The switch at `now`: read again once a second has passed since the
    /// last read, the value read then otherwise.
    pub(crate) fn get(&mut self, now: f64) -> bool {
        match self.last {
            Some((at, value)) if now - at < 1. => value,
            _ => {
                // SAFETY: the reader's live projection; the preference read
                // borrows nothing else.
                let value = unsafe { (self.read)(self.native) };
                self.last = Some((now, value));
                value
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::Setting;
    use std::{
        ffi::c_void,
        ptr,
        sync::atomic::{AtomicBool, AtomicUsize, Ordering::Relaxed},
    };

    static VALUE: AtomicBool = AtomicBool::new(false);
    static READS: AtomicUsize = AtomicUsize::new(0);
    unsafe extern "C" fn read(native: *mut c_void) -> bool {
        assert_eq!(native, ptr::without_provenance_mut(0x5e7));
        READS.fetch_add(1, Relaxed);
        VALUE.load(Relaxed)
    }

    #[test]
    fn a_setting_is_read_at_most_once_a_second() {
        let mut setting = Setting::new(read, ptr::without_provenance_mut(0x5e7));
        assert!(!setting.get(100.));
        assert_eq!(READS.load(Relaxed), 1);
        // Turned on within the second: the value read stays.
        VALUE.store(true, Relaxed);
        assert!(!setting.get(100.999));
        assert_eq!(READS.load(Relaxed), 1);
        // A second after the read, it is read again.
        assert!(setting.get(101.));
        assert!(setting.get(101.5));
        assert_eq!(READS.load(Relaxed), 2);
        VALUE.store(false, Relaxed);
        assert!(!setting.get(103.));
        assert_eq!(READS.load(Relaxed), 3);
    }
}
