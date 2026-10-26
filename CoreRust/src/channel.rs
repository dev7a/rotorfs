//! The host's authenticated channels (RotorFSChannelIO in
//! Core/RotorFSCore.h): each an opaque pointer the host retains,
//! reached through the one table the host fills. The share server's sessions,
//! the peer proof and the route probe make the same full transfers over it:
//! a read checks its stop flag at least every 250 ms until its deadline, and
//! a write is one call that ends by its deadline.
use crate::queue;
use std::{
    ffi::{c_char, c_int, c_void},
    sync::atomic::{AtomicI32, Ordering::SeqCst},
};

/// A channel wait sleeps at most this long between stop checks
/// (TLStopPollMilliseconds).
pub(crate) const STOP_POLL_MILLISECONDS: c_int = 250;

/// RotorFSChannelIO: the host's authenticated channels, each an opaque
/// pointer the host retains. Every entry is required.
#[repr(C)]
pub struct ChannelTable {
    pub read: Option<unsafe extern "C" fn(*mut c_void, *mut u8, usize, c_int) -> isize>,
    pub write: Option<unsafe extern "C" fn(*mut c_void, *const u8, usize, c_int) -> c_int>,
    pub finish: Option<unsafe extern "C" fn(*mut c_void, c_int) -> c_int>,
    pub wait_readable: Option<unsafe extern "C" fn(*mut c_void, c_int) -> c_int>,
    pub peer_closed: Option<unsafe extern "C" fn(*mut c_void) -> c_int>,
    pub cancel: Option<unsafe extern "C" fn(*mut c_void)>,
    pub retain: Option<unsafe extern "C" fn(*mut c_void) -> *mut c_void>,
    pub release: Option<unsafe extern "C" fn(*mut c_void)>,
    pub link_class: Option<unsafe extern "C" fn(*mut c_void) -> *const c_char>,
    pub peer_fingerprint: Option<unsafe extern "C" fn(*mut c_void, *mut c_char) -> c_int>,
    pub peer_certificate: Option<unsafe extern "C" fn(*mut c_void, *mut u8, *mut usize) -> c_int>,
    pub arrival_interface: Option<unsafe extern "C" fn(*mut c_void, *mut c_char) -> c_int>,
}

core_layout! {
    RotorFSChannelIO(ChannelTable): size 96, align 8 {
        read: 0,
        write: 8,
        finish: 16,
        waitReadable = wait_readable: 24,
        peerClosed = peer_closed: 32,
        cancel: 40,
        retain: 48,
        release: 56,
        linkClass = link_class: 64,
        peerFingerprint = peer_fingerprint: 72,
        peerCertificate = peer_certificate: 80,
        arrivalInterface = arrival_interface: 88,
    }
}

/// The entries of a complete channel table.
#[derive(Clone, Copy)]
pub(crate) struct ChannelIo {
    pub(crate) read: unsafe extern "C" fn(*mut c_void, *mut u8, usize, c_int) -> isize,
    pub(crate) write: unsafe extern "C" fn(*mut c_void, *const u8, usize, c_int) -> c_int,
    pub(crate) finish: unsafe extern "C" fn(*mut c_void, c_int) -> c_int,
    pub(crate) wait_readable: unsafe extern "C" fn(*mut c_void, c_int) -> c_int,
    pub(crate) peer_closed: unsafe extern "C" fn(*mut c_void) -> c_int,
    pub(crate) cancel: unsafe extern "C" fn(*mut c_void),
    pub(crate) retain: unsafe extern "C" fn(*mut c_void) -> *mut c_void,
    pub(crate) release: unsafe extern "C" fn(*mut c_void),
    pub(crate) link_class: unsafe extern "C" fn(*mut c_void) -> *const c_char,
    pub(crate) peer_fingerprint: unsafe extern "C" fn(*mut c_void, *mut c_char) -> c_int,
    pub(crate) peer_certificate: unsafe extern "C" fn(*mut c_void, *mut u8, *mut usize) -> c_int,
    pub(crate) arrival_interface: unsafe extern "C" fn(*mut c_void, *mut c_char) -> c_int,
}
impl ChannelIo {
    /// The table's entries, or None when any is missing.
    pub(crate) fn complete(table: &ChannelTable) -> Option<Self> {
        Some(Self {
            read: table.read?,
            write: table.write?,
            finish: table.finish?,
            wait_readable: table.wait_readable?,
            peer_closed: table.peer_closed?,
            cancel: table.cancel?,
            retain: table.retain?,
            release: table.release?,
            link_class: table.link_class?,
            peer_fingerprint: table.peer_fingerprint?,
            peer_certificate: table.peer_certificate?,
            arrival_interface: table.arrival_interface?,
        })
    }
    /// Fills `bytes` from `channel` before `deadline`: 0, or EINTR once
    /// `stop` is nonzero, ETIMEDOUT, or the channel's errno. Each wait checks
    /// the stop flag at least every 250 ms.
    pub(crate) fn read_full(
        &self,
        channel: *mut c_void,
        bytes: *mut u8,
        length: usize,
        deadline: f64,
        stop: &AtomicI32,
    ) -> c_int {
        let mut done = 0;
        while done < length {
            if stop.load(SeqCst) != 0 {
                return libc::EINTR;
            }
            let remaining = deadline - queue::monotonic();
            if remaining <= 0. {
                return libc::ETIMEDOUT;
            }
            let timeout = milliseconds(remaining, STOP_POLL_MILLISECONDS);
            // SAFETY: the caller's writable range, of which the rest from
            // `done` is lent for this call; the host retains the channel.
            let count =
                unsafe { (self.read)(channel, bytes.wrapping_add(done), length - done, timeout) };
            if count == 0 {
                continue;
            }
            if count < 0 {
                return nonzero(count.unsigned_abs() as c_int);
            }
            if count as usize > length - done {
                return libc::EIO;
            }
            done += count as usize;
        }
        0
    }
    /// Writes `bytes` whole to `channel` in one call that ends by `deadline`;
    /// only a cancellation interrupts it sooner.
    pub(crate) fn write_full(
        &self,
        channel: *mut c_void,
        bytes: *const u8,
        length: usize,
        deadline: f64,
    ) -> c_int {
        let remaining = deadline - queue::monotonic();
        if remaining <= 0. {
            return libc::ETIMEDOUT;
        }
        // SAFETY: the caller's initialized range, lent for this call; the
        // host retains the channel.
        unsafe { (self.write)(channel, bytes, length, milliseconds(remaining, c_int::MAX)) }
    }
    /// A proof wait's liveness check of `channel`: 0, EINTR once `stop` is
    /// nonzero, or the channel's errno.
    pub(crate) fn check(&self, channel: *mut c_void, stop: &AtomicI32) -> c_int {
        if stop.load(SeqCst) != 0 {
            return libc::EINTR;
        }
        // SAFETY: the host's retained channel.
        match unsafe { (self.wait_readable)(channel, 0) } {
            ready if ready < 0 => nonzero(ready.unsigned_abs() as c_int),
            _ => 0,
        }
    }
}

/// `error`, or EIO when it is zero.
pub(crate) fn nonzero(error: c_int) -> c_int {
    if error == 0 { libc::EIO } else { error }
}
/// A wait's timeout in milliseconds from `remaining` seconds, at least one.
pub(crate) fn milliseconds(remaining: f64, maximum: c_int) -> c_int {
    ((remaining * 1000.) as c_int).clamp(1, maximum)
}
