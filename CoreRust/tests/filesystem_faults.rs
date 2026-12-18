//! Platform faults on the share server's filesystem path: failures and races a
//! live volume does not produce on demand. This binary defines fstat, fstatat,
//! getattrlistat, fstatfs, readdir and close itself, so the static linker binds
//! every call in it to these definitions, the session's and std's alike. Each
//! forwards to libSystem's function through dlsym(RTLD_NEXT) and, while a case
//! selects a fault, fails the call or alters its result. The session module is compiled
//! into this binary from its source, so the faults reach the code the server
//! runs and the library carries no test entry point.
use errno::{Errno, errno, set_errno};
use std::{
    cell::Cell,
    ffi::{CStr, CString, OsStr},
    fs::{self, File},
    os::{
        fd::{AsRawFd, RawFd},
        unix::{ffi::OsStrExt, fs::MetadataExt},
    },
    path::PathBuf,
};

use libc::{c_char, c_int};
use rotorfs_core::protocol;

#[allow(dead_code)]
#[path = "../src/filesystem.rs"]
mod filesystem;
use filesystem::{Item, Session};

#[derive(Clone, Copy, PartialEq)]
enum Fault {
    None,
    /// fstat fails with EIO.
    Stat,
    /// fstat reports another device for anything but the share root.
    Device,
    /// fstat reports another inode for a regular file.
    Open,
    /// The second fstatat of "target", a scan's, reports another inode.
    Lookup,
    /// The second fstatat of "target", a scan's, reports another device.
    LookupDevice,
    /// fstatat of "target" fails with ENOENT, as for an entry removed after
    /// readdir named it.
    Vanished,
    /// getattrlistat reports another inode for "target".
    Spelled,
    /// getattrlistat reports another device for "target".
    SpelledDevice,
    /// getattrlistat spells "target" as "xarget".
    Respelled,
    /// readdir fails with EIO.
    Directory,
    /// readdir returns an entry with an empty name.
    EmptyName,
    /// fstatfs fails with EIO.
    Space,
    /// close releases the descriptor and then reports EIO.
    Close,
}
/// The fault a case selects and what the overrides observed. Every field is
/// a Cell with a constant initializer, so an override can read it from any
/// call, even during thread teardown, and never holds a borrow across one.
struct Injection {
    fault: Cell<Fault>,
    /// The descriptor of the last fstat, of the last readdir's stream, or of
    /// the last close the Close fault failed.
    captured: Cell<RawFd>,
    root_inode: Cell<u64>,
    targets: Cell<u32>,
    /// getattrlistat reports another directory for "target", so a lookup
    /// scans the directory's entries for its spelling instead.
    scan: Cell<bool>,
}
thread_local! {
    static INJECTION: Injection = const {
        Injection {
            fault: Cell::new(Fault::None),
            captured: Cell::new(-1),
            root_inode: Cell::new(0),
            targets: Cell::new(0),
            scan: Cell::new(false),
        }
    };
}
fn reset(fault: Fault) {
    INJECTION.with(|i| {
        i.fault.set(fault);
        i.captured.set(-1);
        i.targets.set(0);
        i.scan.set(false);
    });
}
/// Selects `fault` with lookups scanning their directory.
fn reset_scanning(fault: Fault) {
    reset(fault);
    INJECTION.with(|i| i.scan.set(true));
}
fn targets() -> u32 {
    INJECTION.with(|i| i.targets.get())
}
fn fault() -> Fault {
    INJECTION.with(|i| i.fault.get())
}
fn captured() -> RawFd {
    INJECTION.with(|i| i.captured.get())
}
/// libSystem's definition of a function this binary overrides.
fn system(name: &CStr) -> *mut libc::c_void {
    // SAFETY: a terminated symbol name; RTLD_NEXT searches the images loaded
    // after this one, where libSystem defines it.
    let function = unsafe { libc::dlsym(libc::RTLD_NEXT, name.as_ptr()) };
    assert!(!function.is_null(), "{name:?} is not in libSystem");
    function
}

/// Darwin's fstat, with the Stat, Device and Open faults.
///
/// # Safety
/// fstat's contract: `out` is writable for one stat record.
#[unsafe(no_mangle)]
unsafe extern "C" fn fstat(fd: c_int, out: *mut libc::stat) -> c_int {
    INJECTION.with(|i| i.captured.set(fd));
    if fault() == Fault::Stat {
        set_errno(Errno(libc::EIO));
        return -1;
    }
    // SAFETY: libSystem's fstat has this signature.
    let real: unsafe extern "C" fn(c_int, *mut libc::stat) -> c_int =
        unsafe { std::mem::transmute(system(c"fstat")) };
    // SAFETY: the caller's descriptor and record, forwarded unchanged.
    let status = unsafe { real(fd, out) };
    if status == 0 {
        // SAFETY: a successful fstat initialized the caller's record.
        let value = unsafe { &mut *out };
        INJECTION.with(|i| match i.fault.get() {
            Fault::Device if value.st_ino != i.root_inode.get() => value.st_dev += 1,
            Fault::Open if value.st_mode & libc::S_IFMT == libc::S_IFREG => value.st_ino += 1,
            _ => {}
        });
    }
    status
}
/// Darwin's fstatat, with the Lookup, LookupDevice and Vanished faults.
///
/// # Safety
/// fstatat's contract: `name` is terminated and `out` is writable for one
/// stat record.
#[unsafe(no_mangle)]
unsafe extern "C" fn fstatat(
    fd: c_int,
    name: *const c_char,
    out: *mut libc::stat,
    flags: c_int,
) -> c_int {
    // SAFETY: the caller's terminated name, read through return.
    let target = unsafe { CStr::from_ptr(name) } == c"target";
    if target && fault() == Fault::Vanished {
        set_errno(Errno(libc::ENOENT));
        return -1;
    }
    // SAFETY: libSystem's fstatat has this signature.
    let real: unsafe extern "C" fn(c_int, *const c_char, *mut libc::stat, c_int) -> c_int =
        unsafe { std::mem::transmute(system(c"fstatat")) };
    // SAFETY: the caller's descriptor, name and record, forwarded unchanged.
    let status = unsafe { real(fd, name, out, flags) };
    if status == 0 && target {
        // SAFETY: a successful fstatat initialized the caller's record.
        let value = unsafe { &mut *out };
        INJECTION.with(|i| {
            i.targets.set(i.targets.get() + 1);
            match i.fault.get() {
                Fault::Lookup if i.targets.get() == 2 => value.st_ino += 1,
                Fault::LookupDevice if i.targets.get() == 2 => value.st_dev += 1,
                _ => {}
            }
        });
    }
    status
}
/// Darwin's getattrlistat, with the Spelled, SpelledDevice and Respelled
/// faults and the scan. It alters a reply of the attributes a lookup asks
/// for: the device at byte 32, the inode at 36, the directory's inode at 44,
/// and the name, which the reference at 24 locates.
///
/// # Safety
/// getattrlistat's contract: `name` is terminated, `list` readable and
/// `reply` writable for `size` bytes.
#[unsafe(no_mangle)]
unsafe extern "C" fn getattrlistat(
    fd: c_int,
    name: *const c_char,
    list: *mut libc::c_void,
    reply: *mut libc::c_void,
    size: libc::size_t,
    options: libc::c_ulong,
) -> c_int {
    // SAFETY: libSystem's getattrlistat has this signature.
    let real: unsafe extern "C" fn(
        c_int,
        *const c_char,
        *mut libc::c_void,
        *mut libc::c_void,
        libc::size_t,
        libc::c_ulong,
    ) -> c_int = unsafe { std::mem::transmute(system(c"getattrlistat")) };
    // SAFETY: the caller's descriptor, name, list and reply, forwarded unchanged.
    let status = unsafe { real(fd, name, list, reply, size, options) };
    // SAFETY: the caller's terminated name, read through return.
    if status != 0 || size < 52 || unsafe { CStr::from_ptr(name) } != c"target" {
        return status;
    }
    // SAFETY: a successful call wrote the reply's length first.
    let length = (unsafe { reply.cast::<u32>().read_unaligned() } as usize).min(size);
    if length >= 52 {
        // SAFETY: a successful call wrote `length` bytes of the reply, which
        // the caller lends for writing.
        let bytes = unsafe { std::slice::from_raw_parts_mut(reply.cast::<u8>(), length) };
        /// Adds one to the native-endian u64 in `field`.
        fn next(field: &mut [u8]) {
            let value = u64::from_ne_bytes(field.try_into().unwrap()) + 1;
            field.copy_from_slice(&value.to_ne_bytes());
        }
        let (fault, scan) = INJECTION.with(|i| (i.fault.get(), i.scan.get()));
        match fault {
            Fault::Spelled => next(&mut bytes[36..44]),
            Fault::SpelledDevice => {
                let device = i32::from_ne_bytes(bytes[32..36].try_into().unwrap()) + 1;
                bytes[32..36].copy_from_slice(&device.to_ne_bytes());
            }
            Fault::Respelled => {
                let offset = i32::from_ne_bytes(bytes[24..28].try_into().unwrap());
                bytes[24 + offset as usize] = b'x';
            }
            _ => {}
        }
        if scan {
            next(&mut bytes[44..52]);
        }
    }
    status
}
/// Darwin's fstatfs, with the Space fault.
///
/// # Safety
/// fstatfs's contract: `out` is writable for one statfs record.
#[unsafe(no_mangle)]
unsafe extern "C" fn fstatfs(fd: c_int, out: *mut libc::statfs) -> c_int {
    if fault() == Fault::Space {
        set_errno(Errno(libc::EIO));
        return -1;
    }
    // SAFETY: libSystem's fstatfs has this signature.
    let real: unsafe extern "C" fn(c_int, *mut libc::statfs) -> c_int =
        unsafe { std::mem::transmute(system(c"fstatfs")) };
    // SAFETY: the caller's descriptor and record, forwarded unchanged.
    unsafe { real(fd, out) }
}
/// Darwin's readdir, with the Directory and EmptyName faults.
///
/// # Safety
/// readdir's contract: `directory` is a live stream.
#[unsafe(no_mangle)]
unsafe extern "C" fn readdir(directory: *mut libc::DIR) -> *mut libc::dirent {
    // SAFETY: the caller's live stream.
    let fd = unsafe { libc::dirfd(directory) };
    INJECTION.with(|i| i.captured.set(fd));
    if fault() == Fault::Directory {
        set_errno(Errno(libc::EIO));
        return std::ptr::null_mut();
    }
    // SAFETY: libSystem's readdir has this signature.
    let real: unsafe extern "C" fn(*mut libc::DIR) -> *mut libc::dirent =
        unsafe { std::mem::transmute(system(c"readdir")) };
    // SAFETY: the caller's stream, forwarded unchanged.
    let entry = unsafe { real(directory) };
    if !entry.is_null() && fault() == Fault::EmptyName {
        // SAFETY: the entry lives in the stream's own writable buffer until the
        // next call on it; its name holds at least the terminating NUL.
        unsafe { (&raw mut (*entry).d_name).cast::<c_char>().write(0) };
    }
    entry
}
/// Darwin's close, with the Close fault.
///
/// # Safety
/// close's contract: the caller owns `fd` and does not use it afterwards.
#[unsafe(no_mangle)]
unsafe extern "C" fn close(fd: c_int) -> c_int {
    // SAFETY: libSystem's close has this signature.
    let real: unsafe extern "C" fn(c_int) -> c_int =
        unsafe { std::mem::transmute(system(c"close")) };
    // SAFETY: the caller's descriptor, forwarded unchanged.
    let status = unsafe { real(fd) };
    if status == 0 && fault() == Fault::Close {
        INJECTION.with(|i| i.captured.set(fd));
        set_errno(Errno(libc::EIO));
        return -1;
    }
    status
}

fn closed(fd: RawFd) {
    assert!(fd >= 0);
    // SAFETY: scalar query only; even stale descriptors are valid query inputs.
    assert_eq!(unsafe { libc::fcntl(fd, libc::F_GETFD) }, -1);
    assert_eq!(errno().0, libc::EBADF);
}
struct Directory {
    path: PathBuf,
    root: File,
}
impl Directory {
    /// A directory mkdtemp makes under /private/tmp, with a name no earlier
    /// run that was killed holds, and the files the cases look up in it.
    fn new() -> Self {
        let mut template = b"/private/tmp/rotorfs-fs-faults.XXXXXX\0".to_vec();
        // SAFETY: a writable terminated template.
        assert!(!unsafe { libc::mkdtemp(template.as_mut_ptr().cast()) }.is_null());
        template.pop();
        let path = PathBuf::from(OsStr::from_bytes(&template));
        let root = File::open(&path).unwrap();
        let inode = root.metadata().unwrap().ino();
        INJECTION.with(|i| i.root_inode.set(inode));
        fs::write(path.join("target"), b"hello").unwrap();
        fs::create_dir(path.join("sub")).unwrap();
        fs::write(path.join("sub/leaf"), []).unwrap();
        Self { path, root }
    }
    fn session(&self) -> Session {
        Session::new(self.root.as_raw_fd(), true, 1).unwrap()
    }
}
impl Drop for Directory {
    fn drop(&mut self) {
        reset(Fault::None);
        fs::remove_dir_all(&self.path).unwrap();
    }
}
fn lookup(s: &Session, path: &[u8]) -> Result<(Item, CString), c_int> {
    s.lookup(path)
}
const READ: u32 = protocol::TLShareRequestFlagOpenRead as u32;

/// A root the session cannot stat is refused, and its duplicate is closed.
fn session_root(d: &Directory) {
    reset(Fault::Stat);
    assert!(matches!(
        Session::new(d.root.as_raw_fd(), true, 1),
        Err(libc::EIO)
    ));
    closed(captured());
    reset(Fault::None);
    assert!(d.root.metadata().is_ok());
}
/// A directory on another device is outside the share, and an item that
/// changes between its stat and its open, or between a lookup's stat and
/// the report or the scan that spells it, is stale: on another device
/// EXDEV, else ESTALE. Every descriptor opened on the way is closed. A
/// lookup the volume reports stats its name once; a report of another
/// directory, or of a spelling that does not match the name, makes it scan
/// the entries, which spell the name.
fn races(d: &Directory) {
    let s = d.session();
    reset(Fault::Device);
    assert!(matches!(s.stat(b"sub/leaf"), Err(libc::EXDEV)));
    closed(captured());
    reset(Fault::Open);
    assert!(matches!(s.open_handle(b"target", READ), Err(libc::ESTALE)));
    closed(captured());
    for (fault, scan, error) in [
        (Fault::Spelled, false, libc::ESTALE),
        (Fault::SpelledDevice, false, libc::EXDEV),
        (Fault::Lookup, true, libc::ESTALE),
        (Fault::LookupDevice, true, libc::EXDEV),
    ] {
        if scan {
            reset_scanning(fault);
        } else {
            reset(fault);
        }
        assert!(matches!(lookup(&s, b"target"), Err(e) if e == error));
    }
    reset(Fault::Lookup);
    let (_, name) = lookup(&s, b"target").unwrap();
    assert_eq!((name.as_c_str(), targets()), (c"target", 1));
    for scan in [false, true] {
        if scan {
            reset_scanning(Fault::None);
        } else {
            reset(Fault::Respelled);
        }
        let (_, name) = lookup(&s, b"target").unwrap();
        assert_eq!((name.as_c_str(), targets()), (c"target", 2));
    }
    reset(Fault::None);
    assert_eq!(s.generation(), 1);
}
/// A directory that fails to read fails the listing and a lookup that scans
/// it, and its stream is closed; an entry with an empty name is
/// ENAMETOOLONG. A lookup the volume reports reads no directory. An entry
/// removed after readdir named it is left out of the listing, and a lookup
/// of it is ENOENT.
fn directories(d: &Directory) {
    let s = d.session();
    for (fault, error) in [
        (Fault::Directory, libc::EIO),
        (Fault::EmptyName, libc::ENAMETOOLONG),
    ] {
        reset(fault);
        assert!(matches!(s.list(b"sub", 0), Err(e) if e == error));
        closed(captured());
        assert_eq!(lookup(&s, b"target").unwrap().1.as_c_str(), c"target");
        reset_scanning(fault);
        assert!(matches!(lookup(&s, b"target"), Err(e) if e == error));
        closed(captured());
    }
    reset(Fault::Vanished);
    let (listing, _, _) = s.list(b"", 0).unwrap();
    let named = |name: &[u8]| listing.as_slice().windows(name.len()).any(|w| w == name);
    assert!(named(b"sub") && !named(b"target"));
    assert!(matches!(lookup(&s, b"target"), Err(libc::ENOENT)));
    reset(Fault::None);
    let (listing, _, _) = s.list(b"sub", 0).unwrap();
    assert!(listing.as_slice().ends_with(b"leaf"));
}
/// A volume that cannot report its size fails StatFS, and a new session on
/// it is refused, so the share server refuses the primary hello that opens
/// one with the error.
fn space(d: &Directory) {
    let s = d.session();
    reset(Fault::Space);
    assert!(matches!(s.space(), Err(libc::EIO)));
    assert!(matches!(
        Session::new(d.root.as_raw_fd(), true, 1),
        Err(libc::EIO)
    ));
    reset(Fault::None);
    assert!(s.space().unwrap().total > 0);
}
/// Closing a handle reports close's error, which is the only durability
/// signal FSKit forwards, and releases the handle and its descriptor once.
fn closing(d: &Directory) {
    let s = d.session();
    let (handle, _) = s.open_handle(b"target", READ).unwrap();
    reset(Fault::Close);
    assert!(matches!(s.close_handle(handle), Err(libc::EIO)));
    let descriptor = captured();
    reset(Fault::None);
    closed(descriptor);
    assert!(matches!(s.close_handle(handle), Err(libc::EBADF)));
}

/// A file whose creation finds it on another device is refused (EXDEV), and
/// the descriptor the creation opened is closed. The file stays, as after
/// any failure once it exists, and the generation has advanced, so a
/// listing that caches the folder reads it again.
fn creating(d: &Directory) {
    let s = d.session();
    reset(Fault::Device);
    assert!(matches!(s.create_file(b"made", 0o444), Err(libc::EXDEV)));
    closed(captured());
    reset(Fault::None);
    assert_eq!(s.generation(), 2);
    fs::remove_file(d.path.join("made")).unwrap();
}

type Case = fn(&Directory);
fn main() {
    let cases: [(&str, Case); 6] = [
        ("session_root", session_root),
        ("races", races),
        ("directories", directories),
        ("space", space),
        ("closing", closing),
        ("creating", creating),
    ];
    let directory = Directory::new();
    for (name, case) in cases {
        case(&directory);
        println!("filesystem fault {name} ... ok");
    }
    // std's calls bind to the overrides too.
    reset(Fault::None);
    directory.root.metadata().unwrap();
    assert_eq!(captured(), directory.root.as_raw_fd());
    println!("filesystem faults: {} cases passed", cases.len());
}
