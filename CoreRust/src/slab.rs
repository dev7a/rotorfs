//! A link's slab as shared memory: one POSIX shared memory object that the
//! Agent creates with the link's queue pair, maps and registers with the
//! device. Its name is unlinked before the object has a length, so nothing
//! opens it by name: the Agent keeps a read-only descriptor of it, which is
//! how another process comes to map the slab, and which lets it map the
//! slab for reading only.
//!
//! A new object is all zeros, as a slab must start.
//!
//! In the sandbox a shared memory object's name starts with one of the
//! process's App Groups and a slash, and holds 31 bytes at most. The host
//! names the group once, before any link is made
//! (`RotorFSSetSharedMemoryGroup`). A process that named none is not
//! sandboxed, and names its objects `/rotorfs-` and a random part, as the
//! host names a region then (`TLLinkRegionName` in
//! Product/TLProductCore.swift).
use crate::region::TLRegionNameBytes;
use errno::errno;
use std::{
    ffi::{CStr, CString, c_char, c_int, c_void},
    os::fd::{AsFd, BorrowedFd, FromRawFd, OwnedFd},
    ptr::{self, NonNull},
    sync::OnceLock,
};

/// The longest name of a shared memory object.
const NAME: usize = TLRegionNameBytes as usize;
/// The fewest random characters a name ends with.
const RANDOM: usize = 8;
/// What a name starts with in a process that named no group.
const UNSANDBOXED: &CStr = c"/rotorfs-";
/// What a name starts with in a process that named its group: the group and
/// a slash.
static PREFIX: OnceLock<CString> = OnceLock::new();

/// Names the App Group that this process creates shared memory under: 0, or
/// EINVAL for no group, an empty one, or one that leaves a name fewer than
/// eight random characters, and EALREADY when another group was named
/// before. The Agent calls this once, before it makes a link.
///
/// # Safety
/// `group` is null or a terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSSetSharedMemoryGroup(group: *const c_char) -> c_int {
    if group.is_null() {
        return libc::EINVAL;
    }
    // SAFETY: the caller's terminated string.
    let group = unsafe { CStr::from_ptr(group) }.to_bytes();
    if group.is_empty() || group.len() + 1 + RANDOM > NAME {
        return libc::EINVAL;
    }
    let mut prefix = group.to_vec();
    prefix.push(b'/');
    // A terminated string holds no other zero.
    let prefix = CString::new(prefix).expect("a group's bytes hold no zero");
    if *PREFIX.get_or_init(|| prefix.clone()) == prefix {
        0
    } else {
        libc::EALREADY
    }
}

/// A fresh name: the process's prefix, then random lower-case letters and
/// digits up to the longest name.
fn name() -> CString {
    const ALPHABET: &[u8; 36] = b"abcdefghijklmnopqrstuvwxyz0123456789";
    let mut name = PREFIX
        .get()
        .map_or(UNSANDBOXED, CString::as_c_str)
        .to_bytes()
        .to_vec();
    let mut random = [0_u8; NAME];
    // SAFETY: an exclusive buffer of this length.
    unsafe { libc::arc4random_buf(random.as_mut_ptr().cast(), random.len()) };
    let room = NAME - name.len();
    name.extend(
        random[..room]
            .iter()
            .map(|byte| ALPHABET[*byte as usize % 36]),
    );
    CString::new(name).expect("a name's bytes hold no zero")
}

/// One slab: the Agent's writable mapping of the whole object, and a
/// read-only descriptor of it.
pub(crate) struct Slab {
    base: NonNull<c_void>,
    bytes: usize,
    descriptor: OwnedFd,
}
// SAFETY: the mapping is the slab's own until it drops, and the slab reads
// and writes none of it.
unsafe impl Send for Slab {}
// SAFETY: as above.
unsafe impl Sync for Slab {}

impl Slab {
    /// A new object of `bytes`, mapped, with no name left. The errno of the
    /// step that failed: EPERM in the sandbox when the host named no group
    /// or one that is not the process's.
    pub(crate) fn create(bytes: usize) -> Result<Self, c_int> {
        if bytes == 0 || bytes > isize::MAX as usize {
            return Err(libc::EINVAL);
        }
        let name = name();
        let flags = libc::O_RDWR | libc::O_CREAT | libc::O_EXCL;
        // SAFETY: a terminated name; the variadic mode is passed with C
        // integer promotion.
        let writable = unsafe { libc::shm_open(name.as_ptr(), flags, 0o600 as c_int) };
        if writable < 0 {
            return Err(errno().0);
        }
        // SAFETY: shm_open returned this descriptor, which nothing else owns.
        let writable = unsafe { OwnedFd::from_raw_fd(writable) };
        // The second descriptor is the same object's: the name is this
        // call's own, random, and created exclusively just above.
        // SAFETY: the terminated name.
        let readable = unsafe { libc::shm_open(name.as_ptr(), libc::O_RDONLY) };
        let opened = errno().0;
        // SAFETY: the terminated name, which goes whether or not the object
        // could be opened again.
        unsafe { libc::shm_unlink(name.as_ptr()) };
        if readable < 0 {
            return Err(opened);
        }
        // SAFETY: shm_open returned this descriptor, which nothing else owns.
        let descriptor = unsafe { OwnedFd::from_raw_fd(readable) };
        // SAFETY: a live descriptor of an object this call just created.
        if unsafe {
            libc::ftruncate(
                std::os::fd::AsRawFd::as_raw_fd(&writable),
                bytes as libc::off_t,
            )
        } != 0
        {
            return Err(errno().0);
        }
        // SAFETY: a live descriptor; the kernel picks the address of a new
        // mapping, and refuses one longer than the object.
        let base = unsafe {
            libc::mmap(
                ptr::null_mut(),
                bytes,
                libc::PROT_READ | libc::PROT_WRITE,
                libc::MAP_SHARED,
                std::os::fd::AsRawFd::as_raw_fd(&writable),
                0,
            )
        };
        if base == libc::MAP_FAILED {
            return Err(errno().0);
        }
        Ok(Self {
            base: NonNull::new(base).expect("a successful mmap is never at address zero"),
            bytes,
            descriptor,
        })
    }
    /// Where the Agent's mapping starts.
    pub(crate) fn base(&self) -> *mut c_void {
        self.base.as_ptr()
    }
    /// The object's length.
    pub(crate) fn bytes(&self) -> usize {
        self.bytes
    }
    /// The read-only descriptor of the object, which lives as long as the
    /// slab: a process handed a duplicate can map the slab for reading and
    /// not for writing.
    pub(crate) fn descriptor(&self) -> BorrowedFd<'_> {
        self.descriptor.as_fd()
    }
}
impl Drop for Slab {
    fn drop(&mut self) {
        // SAFETY: the slab's own mapping of exactly `bytes`. Its owner
        // deregistered it and destroyed the queue pair that posted into it.
        unsafe { libc::munmap(self.base.as_ptr(), self.bytes) };
    }
}

#[cfg(test)]
#[path = "slab_tests.rs"]
mod tests;
