//! The performance page across processes and under platform faults: a writer
//! and a reader in two processes, a FIFO in place of the page, and fstat
//! failing or describing a file the page must not be. This binary defines
//! fstat itself, so the static linker binds the page's calls to it; it
//! forwards to libSystem's through dlsym(RTLD_NEXT) and, while a case selects
//! a fault, fails the call or alters its result. It forks, so it runs alone in
//! its own single-threaded process. The page module is compiled in from its
//! source, so the library carries no test entry point.
use errno::{Errno, errno, set_errno};
use std::{
    cell::Cell,
    ffi::{CStr, CString, OsStr},
    fs,
    os::{fd::RawFd, unix::ffi::OsStrExt},
    path::PathBuf,
};

use libc::c_int;

// Cargo builds this binary with cfg(test) but no harness, so the module's
// unit tests compile without their #[test] functions.
#[macro_use]
#[path = "../src/layout.rs"]
mod layout;
#[allow(dead_code, unused_imports)]
#[path = "../src/telemetry.rs"]
mod telemetry;
use telemetry::{
    NativeReader, RotorFSTelemetryReaderClose, RotorFSTelemetryReaderOpen,
    RotorFSTelemetryReaderRead, Writer,
};

#[derive(Clone, Copy, PartialEq)]
enum Fault {
    None,
    /// fstat fails with EIO.
    Stat,
    /// fstat succeeds, reports a FIFO and leaves an unrelated errno.
    Kind,
    /// fstat succeeds, reports a second link and leaves an unrelated errno.
    Links,
    /// fstat succeeds, reports another owner and leaves an unrelated errno.
    Owner,
}
thread_local! {
    static FAULT: Cell<Fault> = const { Cell::new(Fault::None) };
    /// The descriptor of the last fstat.
    static CAPTURED: Cell<RawFd> = const { Cell::new(-1) };
}

/// Darwin's fstat, with the Stat, Kind, Links and Owner faults.
///
/// # Safety
/// fstat's contract: `out` is writable for one stat record.
#[unsafe(no_mangle)]
unsafe extern "C" fn fstat(fd: c_int, out: *mut libc::stat) -> c_int {
    CAPTURED.with(|c| c.set(fd));
    let fault = FAULT.with(Cell::get);
    if fault == Fault::Stat {
        set_errno(Errno(libc::EIO));
        return -1;
    }
    // SAFETY: RTLD_NEXT searches the images loaded after this one, where
    // libSystem defines fstat.
    let function = unsafe { libc::dlsym(libc::RTLD_NEXT, c"fstat".as_ptr()) };
    assert!(!function.is_null(), "fstat is not in libSystem");
    // SAFETY: libSystem's fstat has this signature.
    let real: unsafe extern "C" fn(c_int, *mut libc::stat) -> c_int =
        unsafe { std::mem::transmute(function) };
    // SAFETY: the caller's descriptor and record, forwarded unchanged.
    let status = unsafe { real(fd, out) };
    if status == 0 && fault != Fault::None {
        // SAFETY: a successful fstat initialized the caller's record.
        let metadata = unsafe { &mut *out };
        match fault {
            Fault::Kind => metadata.st_mode = libc::S_IFIFO | 0o600,
            Fault::Links => metadata.st_nlink = 2,
            Fault::Owner => metadata.st_uid += 1,
            _ => {}
        }
        // A successful call need not clear an older error.
        set_errno(Errno(libc::ERANGE));
    }
    status
}

fn closed(fd: RawFd) {
    assert!(fd >= 0);
    // SAFETY: scalar query only; even stale descriptors are valid query inputs.
    assert_eq!(unsafe { libc::fcntl(fd, libc::F_GETFD) }, -1);
    assert_eq!(errno().0, libc::EBADF);
}
struct Directory(PathBuf);
impl Directory {
    /// A directory mkdtemp makes under /private/tmp, mode 0700, with a name
    /// no earlier run that was killed holds.
    fn new() -> Self {
        let mut template = b"/private/tmp/rotorfs-telemetry-faults.XXXXXX\0".to_vec();
        // SAFETY: a writable terminated template.
        assert!(!unsafe { libc::mkdtemp(template.as_mut_ptr().cast()) }.is_null());
        template.pop();
        Self(PathBuf::from(OsStr::from_bytes(&template)))
    }
    fn file(&self, name: &str) -> CString {
        CString::new(self.0.join(name).into_os_string().into_encoded_bytes()).unwrap()
    }
}
impl Drop for Directory {
    fn drop(&mut self) {
        FAULT.with(|f| f.set(Fault::None));
        fs::remove_dir_all(&self.0).unwrap();
    }
}
fn exists(path: &CStr) -> bool {
    fs::symlink_metadata(path.to_str().unwrap()).is_ok()
}
fn open(path: &CStr) -> Result<NativeReader, c_int> {
    let mut reader = NativeReader {
        descriptor: -1,
        page: std::ptr::null(),
    };
    // SAFETY: a terminated path and a writable reader.
    match unsafe { RotorFSTelemetryReaderOpen(path.as_ptr(), &mut reader) } {
        0 => Ok(reader),
        error => {
            assert!(reader.descriptor == -1 && reader.page.is_null());
            Err(error)
        }
    }
}
/// Waits for a child and reports whether it exited with status 0.
fn exited_cleanly(child: libc::pid_t) -> bool {
    let mut status = 0;
    // SAFETY: our own child and a writable status.
    assert_eq!(unsafe { libc::waitpid(child, &mut status, 0) }, child);
    libc::WIFEXITED(status) && libc::WEXITSTATUS(status) == 0
}

/// The Agent reads the page the extension's process writes: through its own
/// mapping, one read sees the other process's counters and the page's session.
/// Closing the reader closes its descriptor.
fn cross_process(d: &Directory) {
    let path = d.file("counters");
    let writer = Writer::create(&path).unwrap();
    let (first, second) = (0xaaaa_aaaa_aaaa_aaaa_u64, 0x5555_5555_5555_5555_u64);
    // SAFETY: this process is single-threaded here; the child only counts
    // into its inherited shared mapping and exits.
    let child = unsafe { libc::fork() };
    assert!(child >= 0);
    if child == 0 {
        writer.add_read(first);
        writer.add_write(second);
        // SAFETY: leave the child without running the parent's destructors.
        unsafe { libc::_exit(0) };
    }
    assert!(exited_cleanly(child));
    let mut reader = open(&path).unwrap();
    let (mut session, mut read, mut written) = ([0u8; 16], 0, 0);
    // SAFETY: an open reader and writable outputs.
    let status =
        unsafe { RotorFSTelemetryReaderRead(&reader, &mut session, &mut read, &mut written) };
    assert_eq!((status, read, written), (0, first, second));
    let file = fs::read(path.to_str().unwrap()).unwrap();
    assert_eq!(session, <[u8; 16]>::try_from(&file[16..32]).unwrap());
    assert!(session.iter().any(|byte| *byte != 0));
    let descriptor = reader.descriptor;
    // SAFETY: the reader the open export initialized.
    unsafe { RotorFSTelemetryReaderClose(&mut reader) };
    closed(descriptor);
    drop(writer);
    fs::remove_file(path.to_str().unwrap()).unwrap();
}

/// A FIFO at the page's path is refused with EACCES, and opening it never
/// blocks: a child that would wait for a writer is ended by its alarm, which
/// is only a guard against that hang.
fn fifo(d: &Directory) {
    let path = d.file("fifo");
    // SAFETY: a terminated path.
    assert_eq!(unsafe { libc::mkfifo(path.as_ptr(), 0o600) }, 0);
    // SAFETY: this process is single-threaded here; the child only opens the
    // FIFO through the reader and exits.
    let child = unsafe { libc::fork() };
    assert!(child >= 0);
    if child == 0 {
        // SAFETY: a plain timer for this child; its default action ends it.
        unsafe { libc::alarm(60) };
        let result = open(&path);
        // SAFETY: leave the child without running the parent's destructors.
        unsafe {
            libc::_exit(if result.err() == Some(libc::EACCES) {
                0
            } else {
                1
            })
        };
    }
    assert!(exited_cleanly(child));
    fs::remove_file(path.to_str().unwrap()).unwrap();
}

/// A page the writer created but cannot vouch for, because fstat fails or
/// describes another kind of file, a second link or another owner, is closed
/// and unlinked, and the error is the failure's or EACCES, never the errno a
/// successful call left.
fn writer_faults(d: &Directory) {
    let path = d.file("counters");
    for (fault, error) in [
        (Fault::Stat, libc::EIO),
        (Fault::Kind, libc::EACCES),
        (Fault::Links, libc::EACCES),
        (Fault::Owner, libc::EACCES),
    ] {
        FAULT.with(|f| f.set(fault));
        CAPTURED.with(|c| c.set(-1));
        assert_eq!(Writer::create(&path).err(), Some(error));
        FAULT.with(|f| f.set(Fault::None));
        closed(CAPTURED.with(Cell::get));
        assert!(!exists(&path));
    }
    drop(Writer::create(&path).unwrap());
    fs::remove_file(path.to_str().unwrap()).unwrap();
}

/// The reader's own fstat: a failure is its errno; another kind of file (a
/// FIFO with the page's size, mode, link count and owner, which only the
/// file-type check refuses), a second link or another owner is EACCES; the
/// descriptor is closed and the reader holds nothing. Closing an open reader
/// closes its descriptor.
fn reader_faults(d: &Directory) {
    let path = d.file("counters");
    let writer = Writer::create(&path).unwrap();
    for (fault, error) in [
        (Fault::Stat, libc::EIO),
        (Fault::Kind, libc::EACCES),
        (Fault::Links, libc::EACCES),
        (Fault::Owner, libc::EACCES),
    ] {
        FAULT.with(|f| f.set(fault));
        CAPTURED.with(|c| c.set(-1));
        let result = open(&path);
        FAULT.with(|f| f.set(Fault::None));
        assert_eq!(result.err(), Some(error));
        closed(CAPTURED.with(Cell::get));
    }
    let mut reader = open(&path).unwrap();
    let descriptor = reader.descriptor;
    // SAFETY: the reader the open export initialized.
    unsafe { RotorFSTelemetryReaderClose(&mut reader) };
    closed(descriptor);
    drop(writer);
    fs::remove_file(path.to_str().unwrap()).unwrap();
}

type Case = fn(&Directory);
fn main() {
    let cases: [(&str, Case); 4] = [
        ("cross_process", cross_process),
        ("fifo", fifo),
        ("writer_faults", writer_faults),
        ("reader_faults", reader_faults),
    ];
    let directory = Directory::new();
    for (name, case) in cases {
        case(&directory);
        println!("telemetry fault {name} ... ok");
    }
    println!("telemetry faults: {} cases passed", cases.len());
}
