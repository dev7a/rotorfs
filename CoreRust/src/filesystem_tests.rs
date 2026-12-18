//! Policy and lifetime tests drive Session operations against the live Darwin
//! calls and CoreFoundation's name comparison on temporary directories.
//! tests/filesystem_faults.rs injects the platform failures these cannot cause.
use super::*;
use std::{
    fs::{self, File},
    mem::offset_of,
    os::unix::{
        ffi::OsStrExt,
        fs::{FileExt, MetadataExt, PermissionsExt},
    },
    path::{Path, PathBuf},
    sync::{Arc, Barrier},
    thread,
};
const READ: u32 = TLShareRequestFlagOpenRead as u32;
const WRITE: u32 = TLShareRequestFlagOpenWrite as u32;
fn closed(fd: c_int) {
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
    fn new() -> Self {
        Self::at("unit")
    }
    /// A directory mkdtemp makes under /private/tmp, with a name no other
    /// test and no earlier run that was killed holds, and the files the
    /// tests look up in it.
    fn at(name: &str) -> Self {
        let mut template = format!("/private/tmp/rotorfs-fs-{name}.XXXXXX\0").into_bytes();
        // SAFETY: a writable terminated template.
        assert!(!unsafe { libc::mkdtemp(template.as_mut_ptr().cast()) }.is_null());
        template.pop();
        let path = PathBuf::from(std::ffi::OsStr::from_bytes(&template));
        let root = File::open(&path).unwrap();
        fs::write(path.join("target"), b"hello").unwrap();
        fs::create_dir(path.join("sub")).unwrap();
        fs::write(path.join("sub/leaf"), []).unwrap();
        let fifo = CString::new(path.join("fifo").as_os_str().as_bytes()).unwrap();
        // SAFETY: newly created disposable directory and live terminated filename.
        assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o600) }, 0);
        Self { path, root }
    }
    fn session(&self, writable: bool, seed: u64) -> Session {
        Session::new(self.root.as_raw_fd(), writable, seed).unwrap()
    }
}
impl Drop for Directory {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.path).unwrap();
    }
}
fn lookup(s: &Session, path: &[u8]) -> Result<(Item, Vec<u8>)> {
    s.lookup(path).map(|(item, name)| (item, name.into_bytes()))
}
/// The descriptor a session holds for an open handle.
fn descriptor(s: &Session, handle: u64) -> RawFd {
    let state = s.state.lock().unwrap();
    let entry = state.handles.iter().flatten().find(|h| h.value == handle);
    entry.unwrap().descriptor.as_raw_fd()
}
fn refusals(d: &Directory) {
    let s = d.session(true, 1);
    assert!(matches!(s.open_handle(b"fifo", READ), Err(libc::ENOTSUP)));
    assert!(matches!(
        s.symlink(b"missing/link", b"x\0y"),
        Err(libc::EINVAL)
    ));
    assert_eq!(s.generation(), 1);
}
fn info(item: Item, value: fs::Metadata) {
    assert_eq!(item.kind, TLShareItemTypeFile as u32);
    assert_eq!(
        (item.mode, item.uid, item.gid),
        (value.mode() & 0o7777, value.uid(), value.gid())
    );
    assert_eq!(
        (item.links as u64, item.size, item.allocated, item.inode),
        (
            value.nlink(),
            value.size(),
            value.blocks() * 512,
            value.ino()
        )
    );
    assert_eq!(
        (item.seconds, item.nanos as i64),
        (value.mtime(), value.mtime_nsec())
    );
}
fn ownership(d: &Directory) {
    let s = d.session(true, u64::MAX);
    let owned_root = s.root.as_raw_fd();
    let mut handles = Vec::new();
    for i in 0..256 {
        let (handle, item) = s.open_handle(b"target", READ).unwrap();
        assert_eq!(handle, if i == 0 { u64::MAX } else { i });
        handles.push(handle);
        info(item, fs::metadata(d.path.join("target")).unwrap());
    }
    assert!(matches!(s.open_handle(b"target", READ), Err(libc::EMFILE)));
    // A full table refuses a creation before the file exists.
    assert!(matches!(s.create_file(b"spill", 0o600), Err(libc::EMFILE)));
    assert!(fs::symlink_metadata(d.path.join("spill")).is_err());
    assert!(matches!(s.duplicate(handles[0], true), Err(libc::EACCES)));
    assert!(matches!(s.commit_stat(handles[0]), Err(libc::EACCES)));
    let borrowed = File::from(s.duplicate(handles[0], false).unwrap());
    assert_ne!(
        // SAFETY: live owned descriptor; scalar query does not borrow memory.
        unsafe { libc::fcntl(borrowed.as_raw_fd(), libc::F_GETFD) } & libc::FD_CLOEXEC,
        0
    );
    let last = descriptor(&s, handles[255]);
    s.close_handle(handles[255]).unwrap();
    closed(last);
    // A refused creation takes neither the free slot nor a value.
    assert!(matches!(s.create_file(b"target", 0o600), Err(libc::EEXIST)));
    assert_eq!(s.open_handle(b"target", READ).unwrap().0, 256);
    let final_owned = descriptor(&s, 256);
    drop(s);
    closed(owned_root);
    closed(final_owned);
    let mut bytes = [0u8; 5];
    borrowed.read_exact_at(&mut bytes, 0).unwrap();
    assert_eq!(&bytes, b"hello");
    assert!(d.root.metadata().is_ok());
    let s = d.session(false, 1);
    assert_eq!(s.require_write(), Err(libc::EROFS));
    assert!(matches!(s.open_handle(b"", WRITE), Err(libc::EROFS)));
    assert!(matches!(s.create_file(b"spill", 0o600), Err(libc::EROFS)));
    assert_eq!(s.generation(), 1);
}
/// A session that reads each spelling from the directory's entries, as on a
/// volume other than APFS.
fn listing_session(d: &Directory) -> Session {
    let mut s = d.session(false, 1);
    s.apfs = false;
    s
}
/// The inode of what `path` names on the volume, without following a final
/// symlink, or the error lstat finds.
fn found(d: &Directory, path: &str) -> Result<u64> {
    fs::symlink_metadata(d.path.join(path))
        .map(|value| value.ino())
        .map_err(|e| e.raw_os_error().unwrap())
}
/// The inode of the directory that holds the last name of `path`.
fn directory_of(d: &Directory, path: &str) -> u64 {
    let parent = Path::new(path).parent().unwrap();
    fs::metadata(d.path.join(parent)).unwrap().ino()
}
/// A lookup answers the item a name finds and the spelling its directory
/// holds: each hard link by its own name in its own directory, a name in
/// another case where the volume ignores case or in another Unicode
/// normalization form, a directory, and a symbolic link, which it does not
/// follow, as the directory spells each now. APFS reports the spelling, and
/// a scan of the directory's entries, as on another volume, reads the same.
fn spelling(d: &Directory) {
    fs::hard_link(d.path.join("target"), d.path.join("alias")).unwrap();
    fs::hard_link(d.path.join("target"), d.path.join("sub/Link-To-Target")).unwrap();
    fs::write(d.path.join("caf\u{e9}"), []).unwrap();
    std::os::unix::fs::symlink("target", d.path.join("Symlink")).unwrap();
    std::os::unix::fs::symlink("/private", d.path.join("outside")).unwrap();
    let inode = fs::metadata(d.path.join("caf\u{e9}")).unwrap().ino();
    let cafe = fs::read_dir(&d.path)
        .unwrap()
        .map(|e| e.unwrap())
        .find(|e| e.metadata().unwrap().ino() == inode)
        .unwrap()
        .file_name();
    let reported = d.session(false, 1);
    assert!(reported.apfs, "/private/tmp is on APFS");
    for s in [&reported, &listing_session(d)] {
        for (path, stored) in [
            ("target", b"target".as_slice()),
            ("alias", b"alias"),
            ("TARGET", b"target"),
            ("Alias", b"alias"),
            ("sub/Link-To-Target", b"Link-To-Target"),
            ("SUB/link-to-target", b"Link-To-Target"),
            ("SUB", b"sub"),
            ("symlink", b"Symlink"),
            ("caf\u{e9}", cafe.as_bytes()),
            ("cafe\u{301}", cafe.as_bytes()),
            ("CAF\u{c9}", cafe.as_bytes()),
            ("absent", b""),
        ] {
            match found(d, path) {
                Ok(inode) => {
                    let (item, name) = lookup(s, path.as_bytes()).unwrap();
                    assert_eq!(name, stored, "{path}");
                    assert_eq!(
                        (item.inode, item.parent),
                        (inode, directory_of(d, path)),
                        "{path}"
                    );
                }
                Err(error) => assert_eq!(lookup(s, path.as_bytes()).err(), Some(error), "{path}"),
            }
        }
        let (link, _) = lookup(s, b"Symlink").unwrap();
        assert_eq!(link.kind, TLShareItemTypeSymlink as u32);
        let (root, name) = lookup(s, b"").unwrap();
        assert_eq!(root.inode, d.root.metadata().unwrap().ino());
        assert!(name.is_empty());
        // A name renamed on the server is answered as it is spelled now.
        fs::rename(d.path.join("alias"), d.path.join("ALIAS")).unwrap();
        assert_eq!(lookup(s, b"ALIAS").unwrap().1, b"ALIAS");
        if found(d, "alias").is_ok() {
            assert_eq!(lookup(s, b"alias").unwrap().1, b"ALIAS");
        }
        fs::rename(d.path.join("ALIAS"), d.path.join("alias")).unwrap();
        // No lookup leaves the share, by ".." or through a symbolic link.
        assert_eq!(lookup(s, b"sub/../target").err(), Some(libc::EINVAL));
        assert!(matches!(
            lookup(s, b"outside/tmp"),
            Err(libc::ELOOP | libc::ENOTDIR)
        ));
    }
    for name in [
        "alias",
        "sub/Link-To-Target",
        "caf\u{e9}",
        "Symlink",
        "outside",
    ] {
        fs::remove_file(d.path.join(name)).unwrap();
    }
}

fn read_hello(fd: OwnedFd) {
    let file = File::from(fd);
    let mut bytes = [0u8; 5];
    file.read_exact_at(&mut bytes, 0).unwrap();
    assert_eq!(&bytes, b"hello");
}
fn reuse(fd: c_int) -> OwnedFd {
    let replacement = File::open("/dev/null").unwrap();
    if replacement.as_raw_fd() == fd {
        return replacement.into();
    }
    // SAFETY: isolated child test, after all borrowers joined; this descriptor is
    // closed and cannot have been acquired by another test or fixture worker.
    assert_eq!(unsafe { libc::dup2(replacement.as_raw_fd(), fd) }, fd);
    // SAFETY: dup2 returned exactly one new owned descriptor, distinct from replacement.
    unsafe { OwnedFd::from_raw_fd(fd) }
}
fn pinned_root_and_concurrent_handle_retirement(d: &Directory) {
    let original = duplicate(d.root.as_raw_fd()).unwrap();
    let number = original.as_raw_fd();
    let s = Session::new(number, true, 1).unwrap();
    drop(original);
    let replacement = reuse(number);
    assert_eq!(s.stat(b"target").unwrap().size, 5);
    drop(s);
    // SAFETY: replacement remains owned and must not be closed by session teardown.
    assert!(unsafe { libc::fcntl(replacement.as_raw_fd(), libc::F_GETFD) } >= 0);
    drop(replacement);
    let s = Arc::new(d.session(false, 1));
    let (handle, _) = s.open_handle(b"target", READ).unwrap();
    let owned = descriptor(&s, handle);
    let gate = Arc::new(Barrier::new(9));
    let mut threads = Vec::new();
    for _ in 0..8 {
        let s = s.clone();
        let gate = gate.clone();
        threads.push(thread::spawn(move || {
            let held = s.duplicate(handle, false).unwrap();
            gate.wait();
            for _ in 0..1000 {
                match s.handle_stat(handle) {
                    Ok(_) => {}
                    Err(e) => assert_eq!(e, libc::EBADF),
                }
                match s.duplicate(handle, false) {
                    Ok(fd) => read_hello(fd),
                    Err(e) => assert_eq!(e, libc::EBADF),
                }
            }
            read_hello(held);
        }));
    }
    gate.wait();
    s.close_handle(handle).unwrap();
    for t in threads {
        t.join().unwrap();
    }
    let replacement = reuse(owned);
    assert!(matches!(s.duplicate(handle, false), Err(libc::EBADF)));
    assert!(matches!(s.handle_stat(handle), Err(libc::EBADF)));
    drop(s);
    // SAFETY: stale handle probes and final session destruction cannot close the reused fd.
    assert!(unsafe { libc::fcntl(replacement.as_raw_fd(), libc::F_GETFD) } >= 0);
}
#[test]
fn ownership_unicode_and_descriptor_reuse() {
    // The explicit descriptor-number reuse cases must not race unrelated unit
    // tests opening files. Run the actual operations in a single isolated child.
    const CHILD: &str = "ROTORFS_FILESYSTEM_LIFETIME_CHILD";
    if std::env::var_os(CHILD).is_none() {
        let output = crate::child_process::output(
            &std::env::current_exe().unwrap(),
            &[
                "--exact",
                "filesystem::tests::ownership_unicode_and_descriptor_reuse",
                "--test-threads=1",
            ],
            &[(CHILD, "1")],
        );
        // A child that matched no test would also succeed.
        let stdout = String::from_utf8_lossy(&output.stdout);
        assert!(
            output.status.success() && stdout.contains("test result: ok. 1 passed;"),
            "{stdout}\n{}",
            String::from_utf8_lossy(&output.stderr)
        );
        return;
    }
    let directory = Directory::new();
    refusals(&directory);
    ownership(&directory);
    spelling(&directory);
    pinned_root_and_concurrent_handle_retirement(&directory);
    mutation_listing_symlinks_and_open_unlinked_lifetime(&directory);
    mounted_child_is_outside_share();
}

#[test]
fn commit_stat_returns_the_generation_its_stat_produced() {
    let d = Directory::at("commit");
    let s = d.session(true, 1);
    let (handle, _) = s.open_handle(b"target", READ | WRITE).unwrap();
    let (reading, _) = s.open_handle(b"target", READ).unwrap();
    assert!(matches!(s.commit_stat(reading), Err(libc::EACCES)));
    assert!(matches!(s.commit_stat(handle ^ 1 << 40), Err(libc::EBADF)));
    let file = File::from(s.duplicate(handle, true).unwrap());
    let next = std::sync::atomic::AtomicU64::new(5);
    let barrier = Barrier::new(2);
    // Two lanes extend one file and commit alternately: the file only grows,
    // so a stat taken later is never smaller.
    let mut commits: Vec<(u64, u64)> = thread::scope(|scope| {
        let lanes: Vec<_> = (0..2)
            .map(|_| {
                scope.spawn(|| {
                    barrier.wait();
                    (0..200)
                        .map(|_| {
                            let at = next.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                            file.write_all_at(b"x", at).unwrap();
                            let (item, generation) = s.commit_stat(handle).unwrap();
                            (generation, item.size)
                        })
                        .collect::<Vec<_>>()
                })
            })
            .collect();
        lanes
            .into_iter()
            .flat_map(|lane| lane.join().unwrap())
            .collect()
    });
    commits.sort_unstable();
    for pair in commits.windows(2) {
        assert_eq!(pair[1].0, pair[0].0 + 1, "unique, consecutive generations");
        assert!(
            pair[1].1 >= pair[0].1,
            "the higher generation stat-ed later"
        );
    }
    assert_eq!(commits.last().unwrap(), &(s.generation(), 405));
}

#[test]
fn names_match_canonical_spellings_and_ignore_case_unless_sensitive() {
    let nfc = c"caf\u{e9}";
    let nfd = c"cafe\u{301}";
    for sensitive in [false, true] {
        assert!(names_match(nfc, nfd, sensitive));
        assert!(names_match(nfd, nfc, sensitive));
        assert!(!names_match(c"target", c"targets", sensitive));
    }
    assert!(names_match(c"TARGET", c"target", false));
    assert!(!names_match(c"TARGET", c"target", true));
    assert!(names_match(c"CAF\u{c9}", nfd, false));
    assert!(!names_match(c"CAF\u{c9}", nfd, true));
    // Bytes that are not UTF-8 match nothing, not even themselves.
    let invalid = CString::new([b'a', 0xff]).unwrap();
    assert!(!names_match(&invalid, &invalid, false));
    assert!(!names_match(&invalid, c"a", false));
}

#[test]
fn listing_refuses_a_name_longer_than_name_max() {
    let d = Directory::at("names");
    let s = d.session(false, 1);
    fs::create_dir(d.path.join("names")).unwrap();
    // NAME_MAX counts bytes. 127 two-byte characters and one more byte fill
    // it; APFS takes up to 255 characters, so 128 of them exceed it.
    let longest = "\u{e9}".repeat(127) + "a";
    fs::write(d.path.join("names").join(&longest), []).unwrap();
    let (listing, _, _) = s.list(b"names", 0).unwrap();
    assert!(listing_contains(
        listing.as_slice(),
        longest.as_bytes(),
        TLShareItemTypeFile as u64
    ));
    let longer = "\u{e9}".repeat(128);
    match fs::write(d.path.join("names").join(&longer), []) {
        Ok(()) => assert!(matches!(s.list(b"names", 0), Err(libc::ENAMETOOLONG))),
        // A volume that limits names to NAME_MAX bytes cannot hold it.
        Err(e) => assert_eq!(e.raw_os_error(), Some(libc::ENAMETOOLONG)),
    }
}

/// On APFS a lookup reads only the entry it names, so a directory that also
/// holds a name longer than NAME_MAX bytes, which its listing refuses,
/// answers it. A name the directory spells in more than NAME_MAX bytes is
/// ENAMETOOLONG, though a request spells it in fewer, whether APFS reports
/// the spelling or a scan reads it.
#[test]
fn lookup_and_names_longer_than_name_max() {
    let d = Directory::at("long-names");
    let s = d.session(false, 1);
    fs::create_dir(d.path.join("names")).unwrap();
    fs::write(d.path.join("names/short"), []).unwrap();
    fs::write(d.path.join("names").join("\u{e9}".repeat(128)), []).unwrap();
    assert!(matches!(s.list(b"names", 0), Err(libc::ENAMETOOLONG)));
    assert_eq!(
        lookup(&s, b"names/SHORT").map(|(_, name)| name),
        match found(&d, "names/SHORT") {
            Ok(_) => Ok(b"short".to_vec()),
            Err(error) => Err(error),
        }
    );
    // 86 decomposed characters take 258 bytes, composed 172.
    fs::create_dir(d.path.join("spelled")).unwrap();
    fs::write(d.path.join("spelled").join("e\u{301}".repeat(86)), []).unwrap();
    let composed = format!("spelled/{}", "\u{e9}".repeat(86));
    for s in [&s, &listing_session(&d)] {
        assert_eq!(
            lookup(s, composed.as_bytes()).err(),
            Some(libc::ENAMETOOLONG)
        );
    }
}

#[test]
fn space_reports_the_root_volume() {
    let d = Directory::at("space");
    let s = d.session(false, 1);
    let space = s.space().unwrap();
    let path = CString::new(d.path.as_os_str().as_bytes()).unwrap();
    let mut value = MaybeUninit::<libc::statfs>::uninit();
    // SAFETY: terminated path and a writable record.
    let status = unsafe { libc::statfs(path.as_ptr(), value.as_mut_ptr()) };
    assert_eq!(status, 0);
    // SAFETY: a successful statfs initialized the whole record.
    let value = unsafe { value.assume_init() };
    let block = u64::from(value.f_bsize);
    assert_eq!(space.block, block);
    assert_eq!(space.total, value.f_blocks * block);
    assert!(space.free > 0 && space.free <= space.total);
    assert_eq!(space.free % block, 0);
}

/// Restores search and read permission so the fixture can remove the tree.
struct Reopen<'a>(&'a Path);
impl Drop for Reopen<'_> {
    fn drop(&mut self) {
        fs::set_permissions(self.0, fs::Permissions::from_mode(0o755)).unwrap();
    }
}
#[test]
fn permissions_come_from_the_volume() {
    // SAFETY: scalar query.
    if unsafe { libc::geteuid() } == 0 {
        // The superuser passes every permission check.
        return;
    }
    let d = Directory::at("permissions");
    let s = d.session(true, 1);
    let private = d.path.join("private");
    fs::write(&private, b"secret").unwrap();
    fs::set_permissions(&private, fs::Permissions::from_mode(0o200)).unwrap();
    assert_eq!(s.stat(b"private").unwrap().mode, 0o200);
    assert!(matches!(s.open_handle(b"private", READ), Err(libc::EACCES)));
    assert!(matches!(
        s.open_handle(b"private", READ | WRITE),
        Err(libc::EACCES)
    ));
    let closed = d.path.join("closed");
    fs::create_dir(&closed).unwrap();
    fs::write(closed.join("inner"), b"x").unwrap();
    fs::set_permissions(&closed, fs::Permissions::from_mode(0o000)).unwrap();
    let _reopen = Reopen(&closed);
    assert!(matches!(s.stat(b"closed/inner"), Err(libc::EACCES)));
    assert!(matches!(s.list(b"closed", 0), Err(libc::EACCES)));
    assert!(matches!(
        s.create_file(b"closed/new", 0o600),
        Err(libc::EACCES)
    ));
    // Readable but not searchable: the folder opens and reads, and the stat
    // of "inner" fails, which fails the listing rather than dropping it.
    fs::set_permissions(&closed, fs::Permissions::from_mode(0o400)).unwrap();
    assert!(matches!(s.list(b"closed", 0), Err(libc::EACCES)));
}
/// A file's creation hands back a handle that writes and reads the new
/// file whatever mode it is created with, as open(2) with O_CREAT gives its
/// caller a descriptor, and the file keeps that mode, 0 included, less the
/// umask, which refuses a later open. A folder created with no permissions
/// keeps none.
#[test]
fn creation_hands_back_a_writable_handle_whatever_the_mode() {
    use std::os::unix::fs::OpenOptionsExt;
    // SAFETY: scalar query.
    if unsafe { libc::geteuid() } == 0 {
        // The superuser passes every permission check.
        return;
    }
    let d = Directory::at("create");
    // The permission bits the umask leaves, read from a probe rather than
    // umask(2), which would change it under the tests running beside this one.
    let probe = d.path.join(".umask-probe");
    fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o777)
        .open(&probe)
        .unwrap();
    let allowed = fs::metadata(&probe).unwrap().mode() & 0o777;
    fs::remove_file(&probe).unwrap();
    let s = d.session(true, 1);
    for (name, mode) in [
        ("none", 0),
        ("write-only", 0o200),
        ("owner-read", 0o400),
        ("readonly", 0o444),
        ("typed", libc::S_IFREG as u32 | 0o444),
    ] {
        let (handle, item) = s.create_file(name.as_bytes(), mode).unwrap();
        assert_ne!(handle, 0);
        assert_eq!(
            (item.kind, item.mode, item.size),
            (TLShareItemTypeFile as u32, mode & 0o777 & allowed, 0)
        );
        File::from(s.duplicate(handle, true).unwrap())
            .write_all_at(b"created", 0)
            .unwrap();
        // The handle reads as well, as a volume's reads of the file use it.
        let mut bytes = [0u8; 7];
        File::from(s.duplicate(handle, false).unwrap())
            .read_exact_at(&mut bytes, 0)
            .unwrap();
        assert_eq!(&bytes, b"created");
        assert_eq!(s.commit_stat(handle).unwrap().0.size, 7);
        s.synchronize(handle, b"").unwrap();
        s.close_handle(handle).unwrap();
        let path = d.path.join(name);
        assert_eq!(
            fs::symlink_metadata(&path).unwrap().mode() & 0o7777,
            mode & 0o777 & allowed
        );
        assert!(matches!(
            s.open_handle(name.as_bytes(), READ | WRITE),
            Err(libc::EACCES)
        ));
    }
    // Guarded once its creation has run, so a failed creation fails this test
    // instead of aborting the binary with a second panic in the guard's drop.
    let closed = d.path.join("closed");
    let made = s.create_directory(b"closed", 0);
    let _reopen = Reopen(&closed);
    assert_eq!(made.unwrap().mode, 0);
    assert_eq!(fs::symlink_metadata(&closed).unwrap().mode() & 0o7777, 0);
}

fn listing_contains(bytes: &[u8], name: &[u8], kind: u64) -> bool {
    listing_entry(bytes, name, kind).is_some()
}
/// The fixed-size record of the listed entry with this name and kind.
fn listing_entry<'a>(bytes: &'a [u8], name: &[u8], kind: u64) -> Option<&'a [u8]> {
    let mut remaining = bytes;
    while !remaining.is_empty() {
        assert!(remaining.len() >= 80);
        let word =
            |offset| u32::from_be_bytes(remaining[offset..offset + 4].try_into().unwrap()) as u64;
        assert_eq!(word(0), TLShareDirectoryMagic as u64);
        let count = word(12) as usize;
        assert!(count <= remaining.len() - 80);
        if word(4) == kind && &remaining[80..80 + count] == name {
            return Some(&remaining[..80]);
        }
        remaining = &remaining[80 + count..];
    }
    None
}
fn mutation_listing_symlinks_and_open_unlinked_lifetime(d: &Directory) {
    let s = d.session(true, 1);
    assert_eq!(s.generation(), 1);
    assert_eq!(
        s.create_file(b"open.txt", 0o600).unwrap().1.kind,
        TLShareItemTypeFile as u32
    );
    assert_eq!(s.generation(), 2);
    let (handle, _) = s.open_handle(b"open.txt", READ | WRITE).unwrap();
    assert_ne!(handle, 0);
    let value = b"open-unlink-lifetime\0";
    File::from(s.duplicate(handle, true).unwrap())
        .write_all_at(value, 0)
        .unwrap();
    let (item, generation) = s.commit_stat(handle).unwrap();
    assert_eq!((item.size, generation), (value.len() as u64, 3));
    assert_eq!(s.generation(), 3);
    s.remove(b"open.txt", false).unwrap();
    assert!(matches!(s.stat(b"open.txt"), Err(libc::ENOENT)));
    let mut bytes = vec![0u8; value.len()];
    File::from(s.duplicate(handle, false).unwrap())
        .read_exact_at(&mut bytes, 0)
        .unwrap();
    assert_eq!(bytes, value);
    assert_eq!(s.truncate_item(handle, b"", 4).unwrap().size, 4);
    assert_eq!(
        File::from(s.duplicate(handle, false).unwrap())
            .read_at(&mut bytes, 0)
            .unwrap(),
        4
    );
    s.close_handle(handle).unwrap();
    assert!(matches!(s.duplicate(handle, false), Err(libc::EBADF)));
    s.create_file(b"source", 0o600).unwrap();
    s.create_file(b"destination", 0o600).unwrap();
    assert!(matches!(
        s.rename(b"source", b"destination", false),
        Err(libc::EEXIST)
    ));
    s.rename(b"source", b"destination", true).unwrap();
    let item = s.symlink(b"destination-link", b"destination").unwrap();
    assert_eq!((item.kind, item.size), (TLShareItemTypeSymlink as u32, 11));
    let (contents, item) = s.readlink(b"destination-link").unwrap();
    assert_eq!(item.kind, TLShareItemTypeSymlink as u32);
    assert_eq!(contents.as_slice(), b"destination");
    let (listing, verifier, item) = s.list(b"", 0).unwrap();
    assert_eq!(item.kind, TLShareItemTypeDirectory as u32);
    assert_eq!(item.inode, d.root.metadata().unwrap().ino());
    let link = listing_entry(
        listing.as_slice(),
        b"destination-link",
        TLShareItemTypeSymlink as u64,
    )
    .unwrap();
    // The entry names its owner and its parent where TLShareDirectoryEntryWire
    // puts them.
    let field = |at: usize, length: usize| &link[at..][..length];
    assert_eq!(
        u32::from_be_bytes(
            field(offset_of!(protocol::TLShareDirectoryEntryWire, uid), 4)
                .try_into()
                .unwrap()
        ),
        fs::symlink_metadata(d.path.join("destination-link"))
            .unwrap()
            .uid()
    );
    assert_eq!(
        u64::from_be_bytes(
            field(offset_of!(protocol::TLShareDirectoryEntryWire, parentID), 8)
                .try_into()
                .unwrap()
        ),
        item.inode
    );
    let (again, repeated, _) = s.list(b"", 0).unwrap();
    assert_eq!(repeated, verifier);
    assert_eq!(again.as_slice(), listing.as_slice());
    assert_eq!(
        s.rename(b"destination-link", b"renamed-link", false)
            .unwrap()
            .kind,
        TLShareItemTypeSymlink as u32
    );
    assert_eq!(
        s.readlink(b"renamed-link").unwrap().0.as_slice(),
        b"destination"
    );
    s.remove(b"renamed-link", false).unwrap();
    assert_eq!(
        s.stat(b"destination").unwrap().kind,
        TLShareItemTypeFile as u32
    );
    s.create_file(b"later", 0o600).unwrap();
    assert_eq!(
        s.create_file(b".rotorfs-smoke.tmp", 0o600).unwrap().1.kind,
        TLShareItemTypeFile as u32
    );
    s.remove(b".rotorfs-smoke.tmp", false).unwrap();
    assert!(matches!(s.list(b"", verifier), Err(libc::ESTALE)));
    assert_eq!(
        s.symlink(b"escape", b"/etc").unwrap().kind,
        TLShareItemTypeSymlink as u32
    );
    assert_eq!(s.readlink(b"escape").unwrap().0.as_slice(), b"/etc");
    assert!(matches!(
        s.stat(b"escape/passwd"),
        Err(libc::ELOOP | libc::ENOTDIR)
    ));
    s.remove(b"escape", false).unwrap();
    let space = s.space().unwrap();
    assert!(space.total > 0);
    // SAFETY: scalar capability query on the retained pinned root.
    let sensitive = unsafe { libc::fpathconf(d.root.as_raw_fd(), libc::_PC_CASE_SENSITIVE) } != 0;
    assert_eq!(
        space.case_format,
        if sensitive {
            TLShareCaseSensitive
        } else {
            TLShareCaseInsensitivePreserving
        } as u32
    );
    let readonly = d.session(false, 1);
    assert!(matches!(
        readonly.truncate_item(0, b"target", u64::MAX),
        Err(libc::EROFS)
    ));
}
/// A listing leaves out a FIFO and a socket, which the protocol has no type
/// for, and keeps their siblings; a request that names one is refused.
#[test]
fn listing_leaves_out_fifos_and_sockets() {
    let d = Directory::at("special");
    let _socket = std::os::unix::net::UnixListener::bind(d.path.join("socket")).unwrap();
    // A sibling readdir returns after both, so the listing must go on past them.
    fs::write(d.path.join("four"), []).unwrap();
    let order: Vec<_> = fs::read_dir(&d.path)
        .unwrap()
        .map(|entry| entry.unwrap().file_name())
        .collect();
    let at = |name: &str| order.iter().position(|entry| entry == name).unwrap();
    assert!(at("four") > at("fifo").max(at("socket")), "{order:?}");
    let s = d.session(false, 1);
    let (listing, _, _) = s.list(b"", 0).unwrap();
    for name in [&b"fifo"[..], b"socket"] {
        for kind in [
            TLShareItemTypeFile,
            TLShareItemTypeDirectory,
            TLShareItemTypeSymlink,
        ] {
            assert!(!listing_contains(listing.as_slice(), name, kind as u64));
        }
        assert!(matches!(s.stat(name), Err(libc::ENOTSUP)));
        assert!(matches!(lookup(&s, name), Err(libc::ENOTSUP)));
        assert!(matches!(s.open_handle(name, READ), Err(libc::ENOTSUP)));
    }
    assert!(listing_contains(
        listing.as_slice(),
        b"target",
        TLShareItemTypeFile as u64
    ));
    assert!(listing_contains(
        listing.as_slice(),
        b"sub",
        TLShareItemTypeDirectory as u64
    ));
    assert!(listing_contains(
        listing.as_slice(),
        b"four",
        TLShareItemTypeFile as u64
    ));
}
fn mounted_child_is_outside_share() {
    let root = File::open("/").unwrap();
    assert_ne!(
        root.metadata().unwrap().dev(),
        fs::symlink_metadata("/dev").unwrap().dev()
    );
    let s = Session::new(root.as_raw_fd(), false, 1).unwrap();
    assert!(matches!(s.stat(b"dev"), Err(libc::EXDEV)));
    assert!(matches!(lookup(&s, b"dev/null"), Err(libc::EXDEV)));
    assert!(matches!(s.open_handle(b"dev", READ), Err(libc::EXDEV)));
    let (listing, _, _) = s.list(b"", 0).unwrap();
    assert!(!listing_contains(
        listing.as_slice(),
        b"dev",
        TLShareItemTypeDirectory as u64
    ));
    assert!(listing_contains(
        listing.as_slice(),
        b"bin",
        TLShareItemTypeDirectory as u64
    ));
}
