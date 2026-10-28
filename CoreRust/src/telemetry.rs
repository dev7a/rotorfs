//! The performance page: 64 bytes that a data-plane process (the FSKit
//! extension's share reader, the share server) creates, maps shared and counts
//! its whole completed payload transfers into, and that the Agent maps
//! read-only to sample them (RotorFSTelemetryReader). The layout below is the
//! cross-process contract. Every field is read and written atomically, so a
//! page another process changes underneath this one is never a data race here,
//! and the counters, lock-free words at their natural alignment, never tear.
use errno::errno;
use std::{
    ffi::{CStr, CString, c_char, c_int},
    os::fd::{AsRawFd, FromRawFd, IntoRawFd, OwnedFd},
    ptr::{self, NonNull},
    sync::{
        RwLock,
        atomic::{AtomicU8, AtomicU32, AtomicU64, Ordering::Relaxed},
    },
};

const MAGIC: u32 = 0x5250_4654;
const VERSION: u32 = 1;
const BYTES: usize = 64;

/// The page as it lies in the file, in native byte order.
#[repr(C)]
pub struct Page {
    magic: AtomicU32,
    version: AtomicU32,
    size: AtomicU32,
    reserved: AtomicU32,
    session: [AtomicU8; 16],
    read_bytes: AtomicU64,
    written_bytes: AtomicU64,
    reserved2: [AtomicU64; 2],
}
const _: () = assert!(size_of::<Page>() == BYTES && align_of::<Page>() == 8);
const _: () = assert!(
    std::mem::offset_of!(Page, magic) == 0
        && std::mem::offset_of!(Page, version) == 4
        && std::mem::offset_of!(Page, size) == 8
        && std::mem::offset_of!(Page, reserved) == 12
        && std::mem::offset_of!(Page, session) == 16
        && std::mem::offset_of!(Page, read_bytes) == 32
        && std::mem::offset_of!(Page, written_bytes) == 40
        && std::mem::offset_of!(Page, reserved2) == 48
);

/// A page's session and both counters, read with relaxed loads: each value is
/// whole, the three are not one transaction.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Snapshot {
    session: [u8; 16],
    read_bytes: u64,
    written_bytes: u64,
}
impl Page {
    fn valid(&self) -> bool {
        self.magic.load(Relaxed) == MAGIC
            && self.version.load(Relaxed) == VERSION
            && self.size.load(Relaxed) == BYTES as u32
            && self.reserved.load(Relaxed) == 0
            && self.reserved2.iter().all(|word| word.load(Relaxed) == 0)
    }
    fn snapshot(&self) -> Snapshot {
        Snapshot {
            session: self.session.each_ref().map(|byte| byte.load(Relaxed)),
            read_bytes: self.read_bytes.load(Relaxed),
            written_bytes: self.written_bytes.load(Relaxed),
        }
    }
}

/// Maps the page `descriptor` holds, shared, or returns errno.
fn map(descriptor: &OwnedFd, protection: c_int) -> Result<NonNull<Page>, c_int> {
    // SAFETY: a live descriptor; the kernel picks the address of a new mapping.
    let page = unsafe {
        libc::mmap(
            ptr::null_mut(),
            BYTES,
            protection,
            libc::MAP_SHARED,
            descriptor.as_raw_fd(),
            0,
        )
    };
    if page == libc::MAP_FAILED {
        return Err(errno().0);
    }
    Ok(NonNull::new(page.cast()).expect("a successful mmap is never at address zero"))
}
/// Unmaps a page that `map` returned.
///
/// # Safety
/// No reference into the mapping outlives this call.
unsafe fn unmap(page: *const Page) {
    // SAFETY: the caller's mapping of exactly BYTES, referenced no more.
    unsafe { libc::munmap(page.cast_mut().cast(), BYTES) };
}

/// A page this process created and counts into. Dropping it unmaps and closes
/// the page and leaves the file where it is.
pub(crate) struct Writer {
    /// Open as long as the page is mapped; it closes after the unmap.
    _descriptor: OwnedFd,
    page: NonNull<Page>,
}
// SAFETY: the writer owns its mapping, and every access to it is atomic.
unsafe impl Send for Writer {}
// SAFETY: as for Send: shared use only loads and adds atomically.
unsafe impl Sync for Writer {}
impl Writer {
    /// Creates the page at `path`, an absolute path: exclusively, without
    /// following a symbolic link, mode 0600, one link, this user's, 64 bytes,
    /// with a new random session and zero counters, synchronized to its file
    /// before it is returned. On any failure the file it created is closed
    /// and unlinked, and the error is the errno of the step that failed, or
    /// EACCES for a file that is not this user's single-link regular file.
    pub(crate) fn create(path: &CStr) -> Result<Self, c_int> {
        if path.to_bytes().first() != Some(&b'/') {
            return Err(libc::EINVAL);
        }
        let flags =
            libc::O_RDWR | libc::O_CREAT | libc::O_EXCL | libc::O_CLOEXEC | libc::O_NOFOLLOW;
        // SAFETY: a terminated path; Darwin's variadic mode is passed with C
        // integer promotion.
        let fd = unsafe { libc::open(path.as_ptr(), flags, 0o600 as c_int) };
        if fd < 0 {
            return Err(errno().0);
        }
        // SAFETY: open returned this descriptor, which nothing else owns.
        let descriptor = unsafe { OwnedFd::from_raw_fd(fd) };
        let created = Self::initialize(descriptor);
        if created.is_err() {
            // SAFETY: a terminated path. The descriptor is already closed.
            unsafe { libc::unlink(path.as_ptr()) };
        }
        created
    }
    fn initialize(descriptor: OwnedFd) -> Result<Self, c_int> {
        let fd = descriptor.as_raw_fd();
        // SAFETY: a live descriptor.
        if unsafe { libc::fchmod(fd, 0o600) } != 0 {
            return Err(errno().0);
        }
        let mut metadata = std::mem::MaybeUninit::<libc::stat>::uninit();
        // SAFETY: a live descriptor and a writable stat record.
        if unsafe { libc::fstat(fd, metadata.as_mut_ptr()) } != 0 {
            return Err(errno().0);
        }
        // SAFETY: fstat succeeded and initialized the record.
        let metadata = unsafe { metadata.assume_init() };
        // SAFETY: a plain query of this process's effective user.
        let user = unsafe { libc::geteuid() };
        if metadata.st_mode & libc::S_IFMT != libc::S_IFREG
            || metadata.st_uid != user
            || metadata.st_nlink != 1
        {
            return Err(libc::EACCES);
        }
        // SAFETY: a live descriptor of a regular file this process created.
        if unsafe { libc::ftruncate(fd, BYTES as libc::off_t) } != 0 {
            return Err(errno().0);
        }
        let page = map(&descriptor, libc::PROT_READ | libc::PROT_WRITE)?;
        let mut session = [0u8; 16];
        // SAFETY: the new mapping is BYTES long and nothing references it
        // yet; the session buffer is writable for its 16 bytes.
        unsafe {
            ptr::write_bytes(page.as_ptr().cast::<u8>(), 0, BYTES);
            libc::arc4random_buf(session.as_mut_ptr().cast(), session.len());
        }
        let writer = Self {
            _descriptor: descriptor,
            page,
        };
        let p = writer.page();
        p.magic.store(MAGIC, Relaxed);
        p.version.store(VERSION, Relaxed);
        p.size.store(BYTES as u32, Relaxed);
        for (byte, value) in p.session.iter().zip(session) {
            byte.store(value, Relaxed);
        }
        p.read_bytes.store(0, Relaxed);
        p.written_bytes.store(0, Relaxed);
        // SAFETY: the writer's own live mapping of BYTES.
        if unsafe { libc::msync(writer.page.as_ptr().cast(), BYTES, libc::MS_SYNC) } != 0 {
            return Err(errno().0);
        }
        Ok(writer)
    }
    fn page(&self) -> &Page {
        // SAFETY: the mapping lives as long as the writer.
        unsafe { self.page.as_ref() }
    }
    /// The mapped page, borrowed for as long as the writer lives.
    pub(crate) fn pointer(&self) -> *const Page {
        self.page.as_ptr()
    }
    /// Counts one whole completed read; the counter wraps.
    pub(crate) fn add_read(&self, bytes: u64) {
        if bytes != 0 {
            self.page().read_bytes.fetch_add(bytes, Relaxed);
        }
    }
    /// Counts one whole committed write; the counter wraps.
    pub(crate) fn add_write(&self, bytes: u64) {
        if bytes != 0 {
            self.page().written_bytes.fetch_add(bytes, Relaxed);
        }
    }
}
impl Drop for Writer {
    fn drop(&mut self) {
        // SAFETY: the writer's own mapping; no reference to it outlives self.
        // The descriptor closes after it.
        unsafe { unmap(self.page.as_ptr()) };
    }
}

/// The client reader's page, at the path its connection gave it (none for an
/// auxiliary lane). Each session the reader resumes counts on a fresh page:
/// a new file with a new session ID over zeroed counters, which is how the
/// Agent tells the resumed session's throughput from the interrupted one's.
/// The lock lets the page be replaced or closed while no count is in flight.
pub(crate) struct Slot {
    path: Option<CString>,
    page: RwLock<Option<Writer>>,
}
impl Slot {
    /// Creates the page at `path`, if one is given. A page that cannot be
    /// created leaves the reader uncounted.
    pub(crate) fn new(path: Option<&CStr>) -> Self {
        Self {
            page: RwLock::new(path.and_then(|path| Writer::create(path).ok())),
            path: path.map(CStr::to_owned),
        }
    }
    pub(crate) fn add_read(&self, bytes: usize) {
        if let Some(page) = &*self.page.read().unwrap() {
            page.add_read(bytes as u64);
        }
    }
    pub(crate) fn add_write(&self, bytes: usize) {
        if let Some(page) = &*self.page.read().unwrap() {
            page.add_write(bytes as u64);
        }
    }
    /// A resumed session's page: the current one is closed, its file unlinked
    /// (the page is created exclusively, and the broker's directory keeps the
    /// interrupted session's file) and a new one created in its place.
    pub(crate) fn reopen(&self) {
        let mut page = self.page.write().unwrap();
        *page = None;
        if let Some(path) = &self.path {
            // SAFETY: a terminated path.
            unsafe { libc::unlink(path.as_ptr()) };
            *page = Writer::create(path).ok();
        }
    }
    /// Unmaps and closes the page; its file stays.
    pub(crate) fn close(&self) {
        *self.page.write().unwrap() = None;
    }
}

/// The share server's session events read the page's session and counters
/// under their event lock: false for no page or a null output.
///
/// # Safety
/// `page` is null or a writer's live page; each output is null or writable.
pub(crate) unsafe fn snapshot(
    page: *const Page,
    session: *mut [u8; 16],
    read_bytes: *mut u64,
    written_bytes: *mut u64,
) -> bool {
    if session.is_null() || read_bytes.is_null() || written_bytes.is_null() {
        return false;
    }
    // SAFETY: the caller's live page or null.
    let Some(page) = (unsafe { page.as_ref() }) else {
        return false;
    };
    let snapshot = page.snapshot();
    // SAFETY: the caller's writable outputs.
    unsafe {
        *session = snapshot.session;
        *read_bytes = snapshot.read_bytes;
        *written_bytes = snapshot.written_bytes;
    }
    true
}

/// The Agent's read-only mapping of a page (RotorFSTelemetryReader).
#[repr(C)]
pub struct NativeReader {
    pub(crate) descriptor: c_int,
    pub(crate) page: *const Page,
}

core_layout! {
    RotorFSTelemetryReader(NativeReader): size 16, align 8 {
        descriptor: 0,
        page: 8,
    }
}

/// Maps the page at `path` read-only. The path comes from the data-plane
/// process, but the file can be replaced before the Agent opens it, so only
/// this user's single-link mode-0600 regular file of exactly 64 bytes is
/// mapped, and a FIFO or another special file is refused without blocking.
/// Returns 0, EINVAL for a missing or relative path or a missing reader, the
/// errno of a failed open, fstat or mmap, EACCES for any other file, or
/// EPROTO for a page that is not a version-1 page. Only success leaves the
/// reader holding a mapping; EINVAL leaves it untouched.
///
/// # Safety
/// `path` is null or terminated; `reader` is null or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSTelemetryReaderOpen(
    path: *const c_char,
    reader: *mut NativeReader,
) -> c_int {
    // SAFETY: the caller's terminated path or null.
    let path = (!path.is_null()).then(|| unsafe { CStr::from_ptr(path) });
    // SAFETY: the caller's writable reader or null.
    let (Some(path), Some(reader)) = (path, unsafe { reader.as_mut() }) else {
        return libc::EINVAL;
    };
    if path.to_bytes().first() != Some(&b'/') {
        return libc::EINVAL;
    }
    reader.descriptor = -1;
    reader.page = ptr::null();
    let flags = libc::O_RDONLY | libc::O_CLOEXEC | libc::O_NOFOLLOW | libc::O_NONBLOCK;
    // SAFETY: a terminated path.
    let fd = unsafe { libc::open(path.as_ptr(), flags) };
    if fd < 0 {
        return errno().0;
    }
    // SAFETY: open returned this descriptor, which nothing else owns.
    let descriptor = unsafe { OwnedFd::from_raw_fd(fd) };
    let mut metadata = std::mem::MaybeUninit::<libc::stat>::uninit();
    // SAFETY: a live descriptor and a writable stat record.
    if unsafe { libc::fstat(fd, metadata.as_mut_ptr()) } != 0 {
        return errno().0;
    }
    // SAFETY: fstat succeeded and initialized the record.
    let metadata = unsafe { metadata.assume_init() };
    // SAFETY: a plain query of this process's effective user.
    let user = unsafe { libc::geteuid() };
    if metadata.st_mode & libc::S_IFMT != libc::S_IFREG
        || metadata.st_uid != user
        || metadata.st_nlink != 1
        || metadata.st_mode & 0o7777 != 0o600
        || metadata.st_size != BYTES as libc::off_t
    {
        return libc::EACCES;
    }
    let page = match map(&descriptor, libc::PROT_READ) {
        Ok(page) => page,
        Err(error) => return error,
    };
    // SAFETY: a live mapping of BYTES that this reader now owns.
    let valid = unsafe { page.as_ref() }.valid();
    reader.descriptor = descriptor.into_raw_fd();
    reader.page = page.as_ptr();
    if !valid {
        // SAFETY: the reader holds exactly the mapping and descriptor above.
        unsafe { RotorFSTelemetryReaderClose(reader) };
        return libc::EPROTO;
    }
    0
}

/// Reads the session and both counters of an open reader's page, after
/// checking the page again: EINVAL for a null argument, EPROTO for a closed
/// reader or a page that is no longer a version-1 page.
///
/// # Safety
/// `reader` is null or a reader that RotorFSTelemetryReaderOpen initialized
/// (open or closed); each output is null or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSTelemetryReaderRead(
    reader: *const NativeReader,
    session: *mut [u8; 16],
    read_bytes: *mut u64,
    written_bytes: *mut u64,
) -> c_int {
    if reader.is_null() || session.is_null() || read_bytes.is_null() || written_bytes.is_null() {
        return libc::EINVAL;
    }
    // SAFETY: the caller's reader; its page is its own live mapping or null.
    let Some(page) = (unsafe { (*reader).page.as_ref() }) else {
        return libc::EPROTO;
    };
    if !page.valid() {
        return libc::EPROTO;
    }
    let snapshot = page.snapshot();
    // SAFETY: the caller's writable outputs.
    unsafe {
        *session = snapshot.session;
        *read_bytes = snapshot.read_bytes;
        *written_bytes = snapshot.written_bytes;
    }
    0
}

/// Unmaps and closes what an open reader holds and leaves it closed; a null
/// or closed reader is left as it is.
///
/// # Safety
/// `reader` is null or a reader that RotorFSTelemetryReaderOpen initialized,
/// or one holding no mapping (page null) and no descriptor (-1).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSTelemetryReaderClose(reader: *mut NativeReader) {
    // SAFETY: the caller's writable reader or null.
    let Some(reader) = (unsafe { reader.as_mut() }) else {
        return;
    };
    if !reader.page.is_null() {
        // SAFETY: the reader's own mapping, referenced no more.
        unsafe { unmap(reader.page) };
        reader.page = ptr::null();
    }
    if reader.descriptor >= 0 {
        // SAFETY: the reader owns this descriptor and forgets it here.
        unsafe { libc::close(reader.descriptor) };
        reader.descriptor = -1;
    }
}

#[cfg(test)]
#[path = "telemetry_tests.rs"]
mod tests;
