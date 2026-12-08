//! What the peer proof and the route probe share (Core/RotorFSCore.h):
//! the endpoint each opens on an exact device and releases, the lines it
//! writes to the host's event descriptor and to standard error, the failure
//! it leaves its host, and its stop flag.
use crate::{endpoint, fence::Fence, link_watch, protocol, queue, resources};
use errno::{Errno, errno, set_errno};
use std::{
    ffi::{CStr, c_char, c_int},
    io::{self, Write},
    ptr,
    sync::{
        Arc,
        atomic::{AtomicI32, Ordering::SeqCst},
    },
};

pub(crate) const PEER_BYTES: usize = size_of::<protocol::TLRangePeerWire>();

/// Why a run failed: its errno, and the text its host reports, or none when
/// the errno alone describes the failure.
#[derive(Debug, PartialEq)]
pub(crate) struct Failed {
    pub(crate) error: c_int,
    pub(crate) text: Option<String>,
}
impl Failed {
    pub(crate) fn new(error: c_int, text: impl Into<String>) -> Self {
        Self {
            error,
            text: Some(text.into()),
        }
    }
    pub(crate) fn bare(error: c_int) -> Self {
        Self { error, text: None }
    }
}
/// A run's result as its host takes it: 0, or the errno, EIO for none, with
/// the text in `failure`, cut to `bytes` with its NUL, and empty without one.
///
/// # Safety
/// `failure` is null or writable for `bytes` bytes.
pub(crate) unsafe fn report(
    result: Result<(), Failed>,
    failure: *mut c_char,
    bytes: usize,
) -> c_int {
    let (error, text) = match result {
        Ok(()) => (0, None),
        Err(failed) => (
            if failed.error == 0 {
                libc::EIO
            } else {
                failed.error
            },
            failed.text,
        ),
    };
    if !failure.is_null() && bytes > 0 {
        let text = text.as_deref().unwrap_or("").as_bytes();
        let length = text.len().min(bytes - 1);
        // SAFETY: the caller's writable range, which holds `length` bytes
        // and the NUL.
        unsafe {
            ptr::copy_nonoverlapping(text.as_ptr(), failure.cast(), length);
            *failure.add(length) = 0;
        }
    }
    error
}

/// Writes one line to standard error in one write.
pub(crate) fn diagnose(line: &str) {
    let mut bytes = Vec::with_capacity(line.len() + 1);
    bytes.extend_from_slice(line.as_bytes());
    bytes.push(b'\n');
    let _ = io::stderr().write_all(&bytes);
}
/// The C library's text for `error` (strerror).
pub(crate) fn strerror(error: c_int) -> String {
    let mut text = [0 as c_char; 128];
    // SAFETY: a writable buffer of that length; the call terminates what it
    // writes, an unknown errno included.
    unsafe { libc::strerror_r(error, text.as_mut_ptr(), text.len()) };
    text[text.len() - 1] = 0;
    // SAFETY: a terminated buffer.
    unsafe { CStr::from_ptr(text.as_ptr()) }
        .to_string_lossy()
        .into_owned()
}
/// Writes `line` whole to the host's event descriptor: Ok, or the write's
/// errno.
pub(crate) fn emit(descriptor: c_int, line: &[u8]) -> Result<(), c_int> {
    let mut done = 0;
    while done < line.len() {
        // SAFETY: the host's descriptor and the line's initialized rest.
        let count =
            unsafe { libc::write(descriptor, line[done..].as_ptr().cast(), line.len() - done) };
        if count < 0 && errno().0 == libc::EINTR {
            continue;
        }
        if count <= 0 {
            return Err(queue::errno_or(libc::EIO));
        }
        done += count as usize;
    }
    Ok(())
}

/// Clears errno before a call that may leave one: a failure that sets none
/// then reads as EIO rather than as an earlier call's.
pub(crate) fn clear_errno() {
    set_errno(Errno(0));
}
/// The text of a 16-byte identifier, lowercase (uuid_unparse_lower).
pub(crate) fn uuid(bytes: &[u8; 16]) -> String {
    String::from_utf8_lossy(&crate::server::uuid(bytes)).into_owned()
}

/// The flag a run stops on: the host's, or one that never stops without it.
pub(crate) fn stop_flag<'a>(stop: *const AtomicI32) -> &'a AtomicI32 {
    static NEVER: AtomicI32 = AtomicI32::new(0);
    // SAFETY: the host keeps its flag live while the run lasts.
    unsafe { stop.as_ref() }.unwrap_or(&NEVER)
}
/// Sets a run's stop flag.
///
/// # Safety
/// `stop` is null or a live flag.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSHelperRequestStop(stop: *const AtomicI32) {
    // SAFETY: the caller's live flag, or null.
    if let Some(stop) = unsafe { stop.as_ref() } {
        stop.store(1, SeqCst);
    }
}

/// Lowercase hexadecimal text of `bytes`.
pub(crate) fn hex(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut text = String::with_capacity(2 * bytes.len());
    for byte in bytes {
        text.push(DIGITS[(byte >> 4) as usize] as char);
        text.push(DIGITS[(byte & 15) as usize] as char);
    }
    text
}
/// Whether two ranges hold the same bytes, read whole whatever they hold.
pub(crate) fn equal(left: &[u8], right: &[u8]) -> bool {
    left.len() == right.len()
        && left
            .iter()
            .zip(right)
            .fold(0, |difference, (a, b)| difference | (a ^ b))
            == 0
}
/// Overwrites `bytes` with zeros the compiler keeps.
pub(crate) fn zero(bytes: &mut [u8]) {
    // SAFETY: an exclusively borrowed range.
    unsafe { zero_raw(bytes.as_mut_ptr(), bytes.len()) };
}
/// Overwrites `length` bytes at `bytes` with zeros the compiler keeps,
/// without forming a reference to memory a device may still write.
///
/// # Safety
/// `bytes` is writable for `length` bytes.
pub(crate) unsafe fn zero_raw(bytes: *mut u8, length: usize) {
    for index in 0..length {
        // SAFETY: the caller's writable range.
        unsafe { ptr::write_volatile(bytes.add(index), 0) };
    }
}

/// A peer proof's or route probe's endpoint: its owner, a copy of the
/// owner's view, its local peer record, and the fence every post on its
/// queue pair loads, which stays put when the endpoint moves. The link
/// watcher fences it once the endpoint's device loses its peer, from its
/// opening until the owner is destroyed (`_link`). Dropping it destroys the
/// owner, which ends its DMA before the slab is freed.
pub(crate) struct Endpoint {
    pub(crate) owner: *mut resources::Owner,
    pub(crate) view: resources::Resources,
    pub(crate) peer: [u8; PEER_BYTES],
    pub(crate) fence: Arc<Fence>,
    pub(crate) _link: Option<link_watch::Watched>,
}
impl Endpoint {
    /// `depth` slots of `message` bytes on the device `name`, on its route
    /// `gid` when one is given (endpoint::create_helper), or the failed
    /// step's errno, named on standard error. ENOMEM is the device's
    /// refusal of the queue pair itself, and nothing else: any other
    /// step's ENOMEM is ENOBUFS (`endpoint::creation_error`), since a
    /// probe's host takes ENOMEM for a port with no queue pair to give.
    pub(crate) fn open(
        name: &CStr,
        gid: Option<&[u8; 16]>,
        message: u32,
        depth: u32,
    ) -> Result<Self, c_int> {
        let setup = endpoint::create_helper(name, gid, message, depth);
        if setup.error == 0 {
            return Ok(Self::watched(
                name,
                setup.created.owner,
                setup.created.view,
                setup.peer,
            ));
        }
        diagnose(&match setup.stage {
            1 => "prior RDMA resources have not completed teardown".to_owned(),
            2 => "ibv_get_device_list failed".to_owned(),
            3 => format!(
                "RDMA endpoint is not uniquely active: {}",
                name.to_string_lossy()
            ),
            4 => "invalid RDMA endpoint configuration".to_owned(),
            _ => format!(
                "RDMA allocation failed at stage {} (error {}, retained {})",
                setup.created.stage, setup.created.error, setup.created.retained
            ),
        });
        Err(endpoint::creation_error(&setup))
    }
    /// The endpoint of `owner`, whose view is `view`, on the device `name`,
    /// with a fence the link watcher sets once that device loses its peer.
    pub(crate) fn watched(
        name: &CStr,
        owner: *mut resources::Owner,
        view: resources::Resources,
        peer: [u8; PEER_BYTES],
    ) -> Self {
        let fence = Arc::new(Fence::new());
        let link = link_watch::watch(name.to_bytes(), &fence);
        Self {
            owner,
            view,
            peer,
            fence,
            _link: Some(link),
        }
    }
    /// The queue the endpoint's posts and polls take: slots of `message`
    /// bytes from the start of its slab, behind the endpoint's fence.
    pub(crate) fn queue(&self, message: u32) -> queue::Queue {
        // SAFETY: the owner's live memory region, or a test's made-up one,
        // and the endpoint's fence, which outlives the queue's use.
        unsafe { queue::Queue::new(&self.view, message, Arc::as_ptr(&self.fence)) }
    }
}
impl Drop for Endpoint {
    /// Destroys the owner; the link watch, a field, ends after it.
    fn drop(&mut self) {
        // SAFETY: the unique owner creation returned, or null; every borrower
        // of its view is gone.
        let retired = unsafe { resources::RotorFSDestroyRDMAOwner(self.owner) };
        if retired.error != 0 {
            diagnose(&format!(
                "RDMA owner retained at stage {} (error {})",
                retired.stage, retired.error
            ));
        }
    }
}

#[cfg(test)]
#[path = "helper_tests.rs"]
pub(crate) mod tests;
