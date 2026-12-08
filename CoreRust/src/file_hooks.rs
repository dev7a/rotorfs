//! The file reads and writes the share server's lanes make, as the library's
//! tests see them. This test binary defines pread, pwrite and pwritev, so the
//! static linker binds every call in it to these definitions, the read and
//! write engines' and std's alike. Each forwards to libSystem's through
//! dlsym(RTLD_NEXT) unless a hook a test installed claims the call. A hook
//! claims only its own test's calls: descriptors no file can have, or the
//! files it names by device and inode, which a lane's duplicated descriptors
//! still are. The tests that run beside it are untouched.
use std::{
    ffi::{CStr, c_int, c_void},
    sync::{
        Arc, RwLock,
        atomic::{AtomicU64, Ordering},
    },
};

/// One call a hook may claim.
#[derive(Clone, Copy, Debug)]
pub(crate) enum Call {
    Read {
        fd: c_int,
        bytes: *mut u8,
        count: usize,
        offset: u64,
    },
    Write {
        fd: c_int,
        bytes: *const u8,
        count: usize,
        offset: u64,
    },
    /// One pwritev: the `count` vectors at `vectors`, written back to back.
    Gather {
        fd: c_int,
        vectors: *const libc::iovec,
        count: c_int,
        offset: u64,
    },
}
impl Call {
    pub(crate) fn fd(&self) -> c_int {
        match *self {
            Self::Read { fd, .. } | Self::Write { fd, .. } | Self::Gather { fd, .. } => fd,
        }
    }
}
/// Some(result) claims the call, with errno set when the result is -1.
type Hook = dyn Fn(&Call) -> Option<isize> + Send + Sync;
static HOOKS: RwLock<Vec<(u64, Arc<Hook>)>> = RwLock::new(Vec::new());
static NEXT: AtomicU64 = AtomicU64::new(1);

/// A hook, removed when this drops.
#[must_use]
pub(crate) struct Installed(u64);
impl Drop for Installed {
    fn drop(&mut self) {
        let mut hooks = HOOKS.write().unwrap_or_else(|e| e.into_inner());
        hooks.retain(|(id, _)| *id != self.0);
    }
}
pub(crate) fn install(hook: impl Fn(&Call) -> Option<isize> + Send + Sync + 'static) -> Installed {
    let id = NEXT.fetch_add(1, Ordering::Relaxed);
    let mut hooks = HOOKS.write().unwrap_or_else(|e| e.into_inner());
    hooks.push((id, Arc::new(hook)));
    Installed(id)
}
/// The call claimed by the first hook that claims it.
fn claimed(call: Call) -> Option<isize> {
    // A snapshot: a hook may block, or read and write itself, while others
    // install and remove theirs.
    let hooks: Vec<Arc<Hook>> = HOOKS
        .read()
        .unwrap_or_else(|e| e.into_inner())
        .iter()
        .map(|(_, hook)| Arc::clone(hook))
        .collect();
    hooks.iter().find_map(|hook| hook(&call))
}

/// libSystem's definition of a function this binary overrides.
fn system(name: &CStr) -> *mut c_void {
    // SAFETY: a terminated symbol name; RTLD_NEXT searches the images loaded
    // after this one, where libSystem defines it.
    let function = unsafe { libc::dlsym(libc::RTLD_NEXT, name.as_ptr()) };
    assert!(!function.is_null(), "{name:?} is not in libSystem");
    function
}
/// libSystem's pread.
///
/// # Safety
/// pread's contract.
pub(crate) unsafe fn system_pread(fd: c_int, bytes: *mut u8, count: usize, offset: u64) -> isize {
    // SAFETY: libSystem's pread has this signature.
    let real: unsafe extern "C" fn(c_int, *mut c_void, usize, libc::off_t) -> isize =
        unsafe { std::mem::transmute(system(c"pread")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(fd, bytes.cast(), count, offset as libc::off_t) }
}
/// libSystem's pwrite.
///
/// # Safety
/// pwrite's contract.
pub(crate) unsafe fn system_pwrite(
    fd: c_int,
    bytes: *const u8,
    count: usize,
    offset: u64,
) -> isize {
    // SAFETY: libSystem's pwrite has this signature.
    let real: unsafe extern "C" fn(c_int, *const c_void, usize, libc::off_t) -> isize =
        unsafe { std::mem::transmute(system(c"pwrite")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(fd, bytes.cast(), count, offset as libc::off_t) }
}
/// libSystem's pwritev.
///
/// # Safety
/// pwritev's contract.
pub(crate) unsafe fn system_pwritev(
    fd: c_int,
    vectors: *const libc::iovec,
    count: c_int,
    offset: u64,
) -> isize {
    // SAFETY: libSystem's pwritev has this signature.
    let real: unsafe extern "C" fn(c_int, *const libc::iovec, c_int, libc::off_t) -> isize =
        unsafe { std::mem::transmute(system(c"pwritev")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(fd, vectors, count, offset as libc::off_t) }
}
/// The (device, inode) of an open descriptor's file, or None.
pub(crate) fn identity(fd: c_int) -> Option<(u64, u64)> {
    let mut status = std::mem::MaybeUninit::<libc::stat>::uninit();
    // SAFETY: an exclusive output record.
    if unsafe { libc::fstat(fd, status.as_mut_ptr()) } != 0 {
        return None;
    }
    // SAFETY: fstat filled the record.
    let status = unsafe { status.assume_init() };
    Some((status.st_dev as u64, status.st_ino))
}

/// Darwin's pread, or a hook's.
///
/// # Safety
/// pread's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn pread(
    fd: c_int,
    bytes: *mut c_void,
    count: usize,
    offset: libc::off_t,
) -> isize {
    let call = Call::Read {
        fd,
        bytes: bytes.cast(),
        count,
        offset: offset as u64,
    };
    // SAFETY: the caller's arguments, forwarded unchanged.
    claimed(call).unwrap_or_else(|| unsafe { system_pread(fd, bytes.cast(), count, offset as u64) })
}
/// Darwin's pwrite, or a hook's.
///
/// # Safety
/// pwrite's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn pwrite(
    fd: c_int,
    bytes: *const c_void,
    count: usize,
    offset: libc::off_t,
) -> isize {
    let call = Call::Write {
        fd,
        bytes: bytes.cast(),
        count,
        offset: offset as u64,
    };
    // SAFETY: the caller's arguments, forwarded unchanged.
    claimed(call)
        .unwrap_or_else(|| unsafe { system_pwrite(fd, bytes.cast(), count, offset as u64) })
}
/// Darwin's pwritev, or a hook's.
///
/// # Safety
/// pwritev's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn pwritev(
    fd: c_int,
    vectors: *const libc::iovec,
    count: c_int,
    offset: libc::off_t,
) -> isize {
    let call = Call::Gather {
        fd,
        vectors,
        count,
        offset: offset as u64,
    };
    // SAFETY: the caller's arguments, forwarded unchanged.
    claimed(call).unwrap_or_else(|| unsafe { system_pwritev(fd, vectors, count, offset as u64) })
}
