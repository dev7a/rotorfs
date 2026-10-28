//! The performance page through the writer the data plane uses and the reader
//! exports the Agent calls. Forks, a FIFO and fstat faults run in their own
//! process (tests/telemetry_faults.rs).
use super::*;
use std::{
    fs,
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
};

struct Directory(PathBuf);
impl Directory {
    fn new(name: &str) -> Self {
        let path = PathBuf::from(format!(
            "/private/tmp/rotorfs-telemetry-{}-{name}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir(&path).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
        Self(path)
    }
    fn file(&self, name: &str) -> CString {
        CString::new(self.0.join(name).into_os_string().into_encoded_bytes()).unwrap()
    }
}
impl Drop for Directory {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.0).unwrap();
    }
}
fn path(name: &CStr) -> &Path {
    Path::new(name.to_str().unwrap())
}
fn closed_reader() -> NativeReader {
    NativeReader {
        descriptor: -1,
        page: ptr::null(),
    }
}
fn open(name: &CStr) -> Result<NativeReader, c_int> {
    let mut reader = closed_reader();
    // SAFETY: a terminated path and a writable reader.
    match unsafe { RotorFSTelemetryReaderOpen(name.as_ptr(), &mut reader) } {
        0 => Ok(reader),
        error => {
            assert!(reader.descriptor == -1 && reader.page.is_null());
            Err(error)
        }
    }
}
fn read(reader: &NativeReader) -> Result<Snapshot, c_int> {
    let mut snapshot = Snapshot {
        session: [0; 16],
        read_bytes: 0,
        written_bytes: 0,
    };
    // SAFETY: an initialized reader and writable outputs.
    match unsafe {
        RotorFSTelemetryReaderRead(
            reader,
            &mut snapshot.session,
            &mut snapshot.read_bytes,
            &mut snapshot.written_bytes,
        )
    } {
        0 => Ok(snapshot),
        error => Err(error),
    }
}
fn close(reader: &mut NativeReader) {
    // SAFETY: a reader the open export initialized.
    unsafe { RotorFSTelemetryReaderClose(reader) };
    assert!(reader.descriptor == -1 && reader.page.is_null());
}
/// Reads a page through the Agent's reader, start to end.
fn sample(name: &CStr) -> Result<Snapshot, c_int> {
    let mut reader = open(name)?;
    let snapshot = read(&reader);
    close(&mut reader);
    snapshot
}
/// Writes a native-endian word into a page file, as another process could.
fn poke(name: &CStr, offset: u64, bytes: &[u8]) {
    use std::os::unix::fs::FileExt;
    let file = fs::OpenOptions::new().write(true).open(path(name)).unwrap();
    file.write_all_at(bytes, offset).unwrap();
}

/// The writer creates the page: this user's single-link mode-0600 file of 64
/// bytes, holding magic, version 1, size 64, zero reserved words, a non-zero
/// session ID and zero counters, on disk once create returns.
#[test]
fn writer_creates_a_version_1_page() {
    let d = Directory::new("create");
    let name = d.file("counters");
    let writer = Writer::create(&name).unwrap();
    let metadata = fs::symlink_metadata(path(&name)).unwrap();
    assert!(metadata.is_file());
    assert_eq!(metadata.mode() & 0o7777, 0o600);
    assert_eq!((metadata.nlink(), metadata.len()), (1, 64));
    // SAFETY: a query of this process's effective user.
    assert_eq!(metadata.uid(), unsafe { libc::geteuid() });
    let bytes = fs::read(path(&name)).unwrap();
    let word = |at: usize| u32::from_ne_bytes(bytes[at..at + 4].try_into().unwrap());
    assert_eq!(
        (word(0), word(4), word(8), word(12)),
        (0x5250_4654, 1, 64, 0)
    );
    assert!(bytes[16..32].iter().any(|byte| *byte != 0));
    assert!(bytes[32..].iter().all(|byte| *byte == 0));
    let snapshot = writer.page().snapshot();
    assert_eq!(
        snapshot.session,
        <[u8; 16]>::try_from(&bytes[16..32]).unwrap()
    );
    // Each page is a session of its own.
    let other = d.file("other");
    let second = Writer::create(&other).unwrap();
    assert_ne!(second.page().snapshot().session, snapshot.session);
    drop((writer, second));
    // Dropping a writer leaves its file.
    assert_eq!(sample(&name).unwrap().session, snapshot.session);
}

/// Counts add once per call, skip zero and wrap.
#[test]
fn counters_add_and_wrap() {
    let d = Directory::new("counters");
    let name = d.file("counters");
    let writer = Writer::create(&name).unwrap();
    writer.add_read(4096);
    writer.add_write(8192);
    writer.add_read(0);
    writer.add_write(0);
    let snapshot = sample(&name).unwrap();
    assert_eq!((snapshot.read_bytes, snapshot.written_bytes), (4096, 8192));
    writer.page().read_bytes.store(u64::MAX - 4, Relaxed);
    writer.page().written_bytes.store(u64::MAX, Relaxed);
    writer.add_read(10);
    writer.add_write(1);
    let snapshot = sample(&name).unwrap();
    assert_eq!((snapshot.read_bytes, snapshot.written_bytes), (5, 0));
}

/// The writer creates its file or nothing: a relative path is EINVAL, and a
/// file or a symbolic link already at the path is EEXIST and stays.
#[test]
fn writer_refuses_a_path_it_did_not_create() {
    let d = Directory::new("refuse");
    assert_eq!(Writer::create(c"counters").err(), Some(libc::EINVAL));
    assert_eq!(Writer::create(c"").err(), Some(libc::EINVAL));
    let name = d.file("counters");
    fs::write(path(&name), b"someone else's").unwrap();
    assert_eq!(Writer::create(&name).err(), Some(libc::EEXIST));
    assert_eq!(fs::read(path(&name)).unwrap(), b"someone else's");
    let target = d.file("target");
    let link = d.file("link");
    std::os::unix::fs::symlink(path(&target), path(&link)).unwrap();
    assert_eq!(Writer::create(&link).err(), Some(libc::EEXIST));
    assert!(fs::symlink_metadata(path(&link)).unwrap().is_symlink());
    assert!(!path(&target).exists());
    assert_eq!(
        Writer::create(&d.file("missing/counters")).err(),
        Some(libc::ENOENT)
    );
}

/// The reader maps a live page and sees the writer's session and counters,
/// as they change, through its own mapping.
#[test]
fn reader_follows_a_live_page() {
    let d = Directory::new("follow");
    let name = d.file("counters");
    let writer = Writer::create(&name).unwrap();
    let mut reader = open(&name).unwrap();
    assert_eq!(read(&reader).unwrap(), writer.page().snapshot());
    writer.add_read(123);
    writer.add_write(456);
    let snapshot = read(&reader).unwrap();
    assert_eq!((snapshot.read_bytes, snapshot.written_bytes), (123, 456));
    assert_eq!(snapshot.session, writer.page().snapshot().session);
    close(&mut reader);
    // A closed reader has no page; closing again, or a null reader, is nothing.
    assert_eq!(read(&reader).err(), Some(libc::EPROTO));
    close(&mut reader);
    // SAFETY: a null reader is allowed.
    unsafe { RotorFSTelemetryReaderClose(ptr::null_mut()) };
}

/// Only this user's single-link mode-0600 regular file of exactly 64 bytes is
/// mapped: a second link (made with link(2)), another mode, another size, a
/// directory are EACCES; a symbolic link is not followed.
#[test]
fn reader_refuses_any_other_file() {
    let d = Directory::new("refuse-reader");
    let name = d.file("counters");
    let _writer = Writer::create(&name).unwrap();
    assert!(sample(&name).is_ok());

    let second = d.file("second");
    // SAFETY: two terminated paths.
    assert_eq!(unsafe { libc::link(name.as_ptr(), second.as_ptr()) }, 0);
    assert_eq!(fs::metadata(path(&name)).unwrap().nlink(), 2);
    assert_eq!(sample(&name).err(), Some(libc::EACCES));
    assert_eq!(sample(&second).err(), Some(libc::EACCES));
    fs::remove_file(path(&second)).unwrap();
    assert!(sample(&name).is_ok());

    for mode in [0o644, 0o640, 0o400, 0o700, 0o4600] {
        fs::set_permissions(path(&name), fs::Permissions::from_mode(mode)).unwrap();
        assert_eq!(sample(&name).err(), Some(libc::EACCES), "mode {mode:o}");
    }
    fs::set_permissions(path(&name), fs::Permissions::from_mode(0o600)).unwrap();
    assert!(sample(&name).is_ok());

    let page = fs::read(path(&name)).unwrap();
    let file = fs::OpenOptions::new()
        .write(true)
        .open(path(&name))
        .unwrap();
    for size in [0, 8, 63, 65, 4096] {
        file.set_len(size).unwrap();
        assert_eq!(sample(&name).err(), Some(libc::EACCES), "size {size}");
    }
    // Back at 64 bytes, but zeroed: the right file, no page, refused on open.
    file.set_len(64).unwrap();
    assert_eq!(open(&name).err(), Some(libc::EPROTO));
    poke(&name, 0, &page);
    assert!(sample(&name).is_ok());

    let link = d.file("link");
    std::os::unix::fs::symlink(path(&name), path(&link)).unwrap();
    assert_eq!(sample(&link).err(), Some(libc::ELOOP));

    let directory = d.file("directory");
    fs::create_dir(path(&directory)).unwrap();
    fs::set_permissions(path(&directory), fs::Permissions::from_mode(0o600)).unwrap();
    assert_eq!(sample(&directory).err(), Some(libc::EACCES));
    fs::set_permissions(path(&directory), fs::Permissions::from_mode(0o700)).unwrap();
    assert_eq!(sample(&d.file("missing")).err(), Some(libc::ENOENT));
}

/// A file of the right shape that is not a version-1 page is EPROTO on open,
/// and a page that stops being one is EPROTO on the next read.
#[test]
fn reader_checks_the_page_on_open_and_read() {
    let d = Directory::new("invalid");
    let name = d.file("counters");
    let _writer = Writer::create(&name).unwrap();
    let good = fs::read(path(&name)).unwrap();
    // Magic, version, size, reserved and each half of reserved2.
    for (offset, value) in [
        (0, 0x5250_4655u64),
        (4, 2),
        (8, 65),
        (12, 1),
        (48, 1),
        (56, 1 << 63),
    ] {
        let mut reader = open(&name).unwrap();
        let width = if offset < 16 { 4 } else { 8 };
        poke(&name, offset, &value.to_ne_bytes()[..width]);
        assert_eq!(read(&reader).err(), Some(libc::EPROTO), "offset {offset}");
        close(&mut reader);
        assert_eq!(open(&name).err(), Some(libc::EPROTO), "offset {offset}");
        poke(&name, 0, &good);
        assert!(sample(&name).is_ok());
    }
    // Session and counters are the page's own business.
    poke(&name, 16, &[0; 16]);
    poke(&name, 32, &u64::MAX.to_ne_bytes());
    let snapshot = sample(&name).unwrap();
    assert_eq!((snapshot.session, snapshot.read_bytes), ([0; 16], u64::MAX));
}

/// Null and relative arguments are EINVAL, and EINVAL leaves the reader as
/// it was.
#[test]
fn reader_arguments() {
    let d = Directory::new("arguments");
    let name = d.file("counters");
    let _writer = Writer::create(&name).unwrap();
    let mut untouched = NativeReader {
        descriptor: 7,
        page: ptr::dangling(),
    };
    for path in [ptr::null(), c"counters".as_ptr(), c"".as_ptr()] {
        // SAFETY: null or terminated paths and a writable reader.
        let status = unsafe { RotorFSTelemetryReaderOpen(path, &mut untouched) };
        assert_eq!(status, libc::EINVAL);
        assert!(untouched.descriptor == 7 && untouched.page == ptr::dangling());
    }
    // SAFETY: a terminated path and a null reader.
    let status = unsafe { RotorFSTelemetryReaderOpen(name.as_ptr(), ptr::null_mut()) };
    assert_eq!(status, libc::EINVAL);
    let mut reader = open(&name).unwrap();
    let (mut session, mut count) = ([0u8; 16], 0u64);
    // SAFETY: each call passes one null argument and otherwise live outputs.
    unsafe {
        assert_eq!(
            RotorFSTelemetryReaderRead(ptr::null(), &mut session, &mut count, &mut count),
            libc::EINVAL
        );
        assert_eq!(
            RotorFSTelemetryReaderRead(&reader, ptr::null_mut(), &mut count, &mut count),
            libc::EINVAL
        );
        assert_eq!(
            RotorFSTelemetryReaderRead(&reader, &mut session, ptr::null_mut(), &mut count),
            libc::EINVAL
        );
        assert_eq!(
            RotorFSTelemetryReaderRead(&reader, &mut session, &mut count, ptr::null_mut()),
            libc::EINVAL
        );
    }
    close(&mut reader);
}

/// The session events' snapshot: the page's session and counters, false for
/// no page or a missing output.
#[test]
fn session_snapshot() {
    let d = Directory::new("snapshot");
    let writer = Writer::create(&d.file("counters")).unwrap();
    writer.add_read(1000);
    writer.add_write(2000);
    let (mut session, mut read, mut written) = ([0u8; 16], 0, 0);
    // SAFETY: the writer's live page and writable outputs, or nulls.
    unsafe {
        assert!(snapshot(
            writer.pointer(),
            &mut session,
            &mut read,
            &mut written
        ));
        assert!(!snapshot(
            ptr::null(),
            &mut session,
            &mut read,
            &mut written
        ));
        assert!(!snapshot(
            writer.pointer(),
            ptr::null_mut(),
            &mut read,
            &mut written
        ));
        assert!(!snapshot(
            writer.pointer(),
            &mut session,
            ptr::null_mut(),
            &mut written
        ));
        assert!(!snapshot(
            writer.pointer(),
            &mut session,
            &mut read,
            ptr::null_mut()
        ));
    }
    assert_eq!(
        (session, read, written),
        (writer.page().snapshot().session, 1000, 2000)
    );
}

/// The client reader's slot: a page at its path, none without one; each
/// reopen is a new file with a new session over zero counters, even with the
/// old file still there; close unmaps and keeps the file.
#[test]
fn slot_reopens_a_fresh_page() {
    let d = Directory::new("slot");
    let none = Slot::new(None);
    none.add_read(1);
    none.reopen();
    assert!(none.page.read().unwrap().is_none());

    let name = d.file("t");
    let slot = Slot::new(Some(&name));
    slot.add_read(4096);
    slot.add_write(2048);
    let first = sample(&name).unwrap();
    assert_eq!((first.read_bytes, first.written_bytes), (4096, 2048));
    let inode = fs::metadata(path(&name)).unwrap().ino();
    slot.reopen();
    let second = sample(&name).unwrap();
    assert_ne!(second.session, first.session);
    assert_eq!((second.read_bytes, second.written_bytes), (0, 0));
    assert_ne!(fs::metadata(path(&name)).unwrap().ino(), inode);
    slot.add_write(10);
    assert_eq!(sample(&name).unwrap().written_bytes, 10);
    slot.close();
    assert!(slot.page.read().unwrap().is_none());
    slot.add_write(10);
    assert_eq!(sample(&name).unwrap().written_bytes, 10);

    // A page that cannot be created leaves the slot uncounted.
    let missing = d.file("missing/t");
    let slot = Slot::new(Some(&missing));
    assert!(slot.page.read().unwrap().is_none());
    slot.add_read(1);
    slot.reopen();
    assert!(slot.page.read().unwrap().is_none());
}
