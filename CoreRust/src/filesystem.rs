//! Confined filesystem sessions. Rust owns descriptors, handles, traversal and
//! mutations, reads Darwin's stat, statfs, attribute and directory records
//! through libc, and matches names with CoreFoundation's Unicode comparison.
use crate::protocol::{
    self, NAME_MAX, TLShareCaseInsensitivePreserving, TLShareCaseSensitive, TLShareDirectoryMagic,
    TLShareItemTypeDirectory, TLShareItemTypeFile, TLShareItemTypeSymlink,
    TLShareMaximumDirectoryBytes, TLShareMaximumSymlinkBytes, TLShareOperationCreateFile,
    TLShareOperationCreateSymlink, TLShareOperationTruncate, TLShareOperationWrite,
    TLShareReadBatchMaximum, TLShareRequestFlagOpenRead, TLShareRequestFlagOpenWrite,
};
use errno::{Errno, errno, set_errno};
use libc::{c_char, c_int, c_long, c_ulong, c_void};
use std::{
    ffi::{CStr, CString},
    mem::MaybeUninit,
    os::fd::{AsRawFd, FromRawFd, IntoRawFd, OwnedFd, RawFd},
    ptr::{self, NonNull},
    slice,
    sync::{
        Mutex,
        atomic::{AtomicU64, Ordering},
    },
};
type Result<T> = std::result::Result<T, c_int>;
const MAX_HANDLES: usize = 256;
/// Darwin's fcntl command that starts a file's writeback (`<sys/fcntl.h>`),
/// which the libc crate lacks.
pub(crate) const F_FLUSH_DATA: c_int = 40;

/// The facts the server keeps from a stat record, converted as the wire
/// carries them.
#[derive(Clone, Copy)]
struct Stat {
    device: u64,
    inode: u64,
    links: u64,
    size: u64,
    blocks: u64,
    seconds: i64,
    mode: u32,
    uid: u32,
    gid: u32,
    nanos: i32,
}
#[derive(Default, Clone, Copy)]
pub(crate) struct Item {
    pub(crate) kind: u32,
    pub(crate) mode: u32,
    pub(crate) uid: u32,
    pub(crate) gid: u32,
    pub(crate) links: u32,
    pub(crate) size: u64,
    pub(crate) allocated: u64,
    pub(crate) inode: u64,
    pub(crate) parent: u64,
    pub(crate) seconds: i64,
    pub(crate) nanos: i32,
}
pub(crate) struct Space {
    pub(crate) total: u64,
    pub(crate) free: u64,
    pub(crate) block: u64,
    pub(crate) case_format: u32,
}

/// CoreFoundation's string comparison. CFString.h and CFBase.h fix these
/// values in the macOS ABI: kCFStringEncodingUTF8, kCFCompareCaseInsensitive,
/// kCFCompareNonliteral and kCFCompareEqualTo.
const UTF8: u32 = 0x0800_0100;
const CASE_INSENSITIVE: usize = 1;
const NONLITERAL: usize = 16;
const EQUAL: isize = 0;
#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFStringCreateWithCString(
        allocator: *const c_void,
        bytes: *const c_char,
        encoding: u32,
    ) -> *const c_void;
    fn CFStringCompare(left: *const c_void, right: *const c_void, options: usize) -> isize;
    fn CFRelease(object: *const c_void);
}
/// One owned CFString.
struct CFString(NonNull<c_void>);
impl CFString {
    /// None when the bytes are not UTF-8.
    fn new(bytes: &CStr) -> Option<Self> {
        // SAFETY: a terminated string, read through return; a null allocator
        // selects the default one, and the CFString copies the bytes.
        let value = unsafe { CFStringCreateWithCString(ptr::null(), bytes.as_ptr(), UTF8) };
        NonNull::new(value.cast_mut()).map(Self)
    }
}
impl Drop for CFString {
    fn drop(&mut self) {
        // SAFETY: releases the one reference CFStringCreateWithCString returned.
        unsafe { CFRelease(self.0.as_ptr()) }
    }
}
/// Whether two names spell the same name: canonically equivalent spellings
/// (NFC and NFD) match, and so do different cases unless the volume is case
/// sensitive. A name that is not UTF-8 matches nothing.
pub(crate) fn names_match(left: &CStr, right: &CStr, sensitive: bool) -> bool {
    let (Some(left), Some(right)) = (CFString::new(left), CFString::new(right)) else {
        return false;
    };
    let options = NONLITERAL | if sensitive { 0 } else { CASE_INSENSITIVE };
    // SAFETY: both strings are owned and live through the comparison.
    unsafe { CFStringCompare(left.0.as_ptr(), right.0.as_ptr(), options) == EQUAL }
}

fn status(value: c_int) -> Result<()> {
    if value == 0 { Ok(()) } else { Err(errno().0) }
}
fn fd(value: c_int) -> Result<OwnedFd> {
    if value < 0 {
        return Err(errno().0);
    }
    // SAFETY: only called on successful descriptor-creating system calls.
    Ok(unsafe { OwnedFd::from_raw_fd(value) })
}
fn duplicate(descriptor: RawFd) -> Result<OwnedFd> {
    // SAFETY: descriptor remains borrowed by the owner throughout duplication.
    fd(unsafe { libc::fcntl(descriptor, libc::F_DUPFD_CLOEXEC, 3 as c_int) })
}
fn open(parent: RawFd, name: &CStr, flags: c_int, mode: u32) -> Result<OwnedFd> {
    // SAFETY: terminated name, live parent. Darwin openat's variadic mode is
    // passed with C integer promotion; it is ignored unless O_CREAT is set.
    fd(unsafe { libc::openat(parent, name.as_ptr(), flags, mode as c_int) })
}
fn conf(fd: RawFd, name: c_int) -> Result<c_long> {
    set_errno(Errno(0));
    // SAFETY: live borrowed descriptor and a pathconf selector.
    let value = unsafe { libc::fpathconf(fd, name) };
    if value < 0 {
        Err(match errno().0 {
            0 => libc::ENOTSUP,
            error => error,
        })
    } else {
        Ok(value)
    }
}
/// Whether the volume that holds `descriptor` tells names apart by case.
fn case_sensitive(descriptor: RawFd) -> Result<bool> {
    Ok(conf(descriptor, libc::_PC_CASE_SENSITIVE)? != 0)
}
fn cstring(bytes: &[u8]) -> Result<CString> {
    CString::new(bytes).map_err(|_| libc::EINVAL)
}
/// The facts of `name` in the directory `descriptor`, not following a final
/// symlink, or of `descriptor` itself when there is no name.
fn stat_fd(descriptor: RawFd, name: Option<&CStr>) -> Result<Stat> {
    let mut value = MaybeUninit::<libc::stat>::uninit();
    // SAFETY: live borrowed descriptor, terminated name and a writable record.
    status(unsafe {
        match name {
            None => libc::fstat(descriptor, value.as_mut_ptr()),
            Some(name) => libc::fstatat(
                descriptor,
                name.as_ptr(),
                value.as_mut_ptr(),
                libc::AT_SYMLINK_NOFOLLOW,
            ),
        }
    })?;
    // SAFETY: a successful stat initialized the whole record.
    let value = unsafe { value.assume_init() };
    Ok(Stat {
        device: value.st_dev as u64,
        inode: value.st_ino,
        links: u64::from(value.st_nlink),
        size: value.st_size as u64,
        blocks: value.st_blocks as u64,
        seconds: value.st_mtime,
        mode: u32::from(value.st_mode),
        uid: value.st_uid,
        gid: value.st_gid,
        nanos: value.st_mtime_nsec as i32,
    })
}
/// The device and inode of `descriptor`.
pub(crate) fn identity(descriptor: RawFd) -> Result<(u64, u64)> {
    stat_fd(descriptor, None).map(|value| (value.device, value.inode))
}
/// What getattrlist reports for a name in a directory: the name as the
/// directory holds it, and the item's device, inode and directory's inode.
struct Spelled {
    name: CString,
    device: u64,
    inode: u64,
    directory: u64,
}
/// The attributes `spelled_at` reads besides the set getattrlist returned.
const SPELLED: libc::attrgroup_t =
    libc::ATTR_CMN_NAME | libc::ATTR_CMN_DEVID | libc::ATTR_CMN_FILEID | libc::ATTR_CMN_PARENTID;
/// What the volume reports for `name` in the directory `descriptor`, not
/// following a final symlink, or None when the reply lacks part of it. The
/// reply holds its length, the set of returned attributes, the name's
/// reference, the device, the inode and the directory's inode, each at the
/// 4-byte alignment getattrlist packs, then the name's bytes. A name that is
/// empty or longer than NAME_MAX bytes is ENAMETOOLONG, as in a listing.
fn spelled_at(descriptor: RawFd, name: &CStr) -> Result<Option<Spelled>> {
    const FIXED: usize = 52;
    let mut list = libc::attrlist {
        bitmapcount: libc::ATTR_BIT_MAP_COUNT,
        reserved: 0,
        commonattr: libc::ATTR_CMN_RETURNED_ATTRS | SPELLED,
        volattr: 0,
        dirattr: 0,
        fileattr: 0,
        forkattr: 0,
    };
    let mut reply = [0u8; FIXED + libc::PATH_MAX as usize];
    // SAFETY: live borrowed descriptor, terminated name, and the list and the
    // reply, both writable for their whole size, borrowed through the call.
    status(unsafe {
        libc::getattrlistat(
            descriptor,
            name.as_ptr(),
            (&raw mut list).cast(),
            reply.as_mut_ptr().cast(),
            reply.len(),
            libc::FSOPT_NOFOLLOW as c_ulong,
        )
    })?;
    let word = |at: usize| u32::from_ne_bytes(reply[at..at + 4].try_into().unwrap());
    let wide = |at: usize| u64::from_ne_bytes(reply[at..at + 8].try_into().unwrap());
    let length = (word(0) as usize).min(reply.len());
    if length < FIXED || word(4) & SPELLED != SPELLED {
        return Ok(None);
    }
    // The reference's offset counts from the reference itself, and its
    // length counts the terminating NUL.
    let start = 24usize.wrapping_add_signed(word(24) as i32 as isize);
    let Some(bytes) = start
        .checked_add(word(28) as usize)
        .filter(|end| start >= FIXED && *end <= length)
        .map(|end| &reply[start..end])
    else {
        return Ok(None);
    };
    let Ok(spelled) = CStr::from_bytes_until_nul(bytes) else {
        return Ok(None);
    };
    if spelled.is_empty() || spelled.count_bytes() > NAME_MAX as usize {
        return Err(libc::ENAMETOOLONG);
    }
    Ok(Some(Spelled {
        name: spelled.to_owned(),
        // dev_t is signed: widen it as stat_fd widens st_dev.
        device: word(32) as i32 as u64,
        inode: wide(36),
        directory: wide(44),
    }))
}
/// The directory that holds the last name of `path`, a relative path, and
/// that name: each ancestor is opened from `root` with `flags`, and one on
/// another device than `device` is EXDEV.
pub(crate) fn parent(
    root: RawFd,
    device: u64,
    path: &[u8],
    flags: c_int,
) -> Result<(OwnedFd, CString)> {
    if !protocol::relative_path(path, false) {
        return Err(libc::EINVAL);
    }
    let mut components = path.rsplitn(2, |&b| b == b'/');
    let name = cstring(components.next().unwrap())?;
    let mut current = duplicate(root)?;
    if let Some(ancestors) = components.next() {
        for component in ancestors.split(|&b| b == b'/') {
            let next = open(current.as_raw_fd(), &cstring(component)?, flags, 0)?;
            if stat_fd(next.as_raw_fd(), None)?.device != device {
                return Err(libc::EXDEV);
            }
            current = next;
        }
    }
    Ok((current, name))
}
/// The record of the volume that holds `descriptor`.
fn volume(descriptor: RawFd) -> Result<libc::statfs> {
    let mut value = MaybeUninit::<libc::statfs>::uninit();
    // SAFETY: live borrowed descriptor and a writable record.
    status(unsafe { libc::fstatfs(descriptor, value.as_mut_ptr()) })?;
    // SAFETY: a successful fstatfs initialized the whole record.
    Ok(unsafe { value.assume_init() })
}
/// The volume's total blocks, the blocks available to an unprivileged user,
/// and the block size.
fn blocks(descriptor: RawFd) -> Result<(u64, u64, u64)> {
    let value = volume(descriptor)?;
    Ok((value.f_blocks, value.f_bavail, u64::from(value.f_bsize)))
}
impl Stat {
    fn kind(&self) -> libc::mode_t {
        self.mode as libc::mode_t & libc::S_IFMT
    }
    fn validate(&self) -> Result<()> {
        if [libc::S_IFREG, libc::S_IFDIR, libc::S_IFLNK].contains(&self.kind()) {
            Ok(())
        } else {
            Err(libc::ENOTSUP)
        }
    }
    fn item(&self, parent: u64) -> Item {
        Item {
            kind: if self.kind() == libc::S_IFDIR {
                TLShareItemTypeDirectory as u64
            } else if self.kind() == libc::S_IFLNK {
                TLShareItemTypeSymlink as u64
            } else {
                TLShareItemTypeFile as u64
            } as u32,
            mode: self.mode & 0o7777,
            uid: self.uid,
            gid: self.gid,
            links: self.links as u32,
            size: self.size,
            allocated: self.blocks.wrapping_mul(512),
            inode: self.inode,
            parent,
            seconds: self.seconds,
            nanos: self.nanos,
        }
    }
}
struct Handle {
    value: u64,
    descriptor: OwnedFd,
    writable: bool,
}
struct State {
    next: u64,
    handles: [Option<Handle>; MAX_HANDLES],
}
impl State {
    /// A slot no handle holds: EMFILE when every slot holds one.
    fn free(&self) -> Result<usize> {
        self.handles
            .iter()
            .position(Option::is_none)
            .ok_or(libc::EMFILE)
    }
    /// Puts `descriptor` in the free `slot` under the next value that is not
    /// 0 and that no other handle holds, and returns that value.
    fn insert(&mut self, slot: usize, descriptor: OwnedFd, writable: bool) -> u64 {
        let value = loop {
            let value = self.next;
            self.next = self.next.wrapping_add(1);
            if value != 0 && !self.handles.iter().flatten().any(|h| h.value == value) {
                break value;
            }
        };
        self.handles[slot] = Some(Handle {
            value,
            descriptor,
            writable,
        });
        value
    }
}
pub struct Session {
    root: OwnedFd,
    device: u64,
    /// Whether the share's volume is APFS, whose getattrlist names an item
    /// as its directory holds it, whatever spelling found it.
    apfs: bool,
    writable: bool,
    generation: AtomicU64,
    state: Mutex<State>,
}
struct Directory {
    native: NonNull<libc::DIR>,
    fd: RawFd,
}
impl Directory {
    fn new(descriptor: OwnedFd) -> Result<Self> {
        let raw = descriptor.as_raw_fd();
        // SAFETY: fdopendir consumes descriptor only on success; OwnedFd closes
        // it on failure. Directory owns it through closedir after success.
        let native = NonNull::new(unsafe { libc::fdopendir(raw) }).ok_or_else(errno)?;
        let _ = descriptor.into_raw_fd();
        Ok(Self { native, fd: raw })
    }
    /// The next entry's name, or None at the end. A name that is empty or
    /// longer than NAME_MAX bytes is ENAMETOOLONG: no request could name it.
    fn next(&self) -> Result<Option<CString>> {
        set_errno(Errno(0));
        // SAFETY: the stream is owned and live.
        let entry = unsafe { libc::readdir(self.native.as_ptr()) };
        if entry.is_null() {
            return match errno().0 {
                0 => Ok(None),
                error => Err(error),
            };
        }
        // SAFETY: the entry stays valid until the next call on this stream.
        // Its name ends with a NUL inside the record, and strnlen reads no
        // further than that NUL or NAME_MAX + 1 bytes.
        let (name, length) = unsafe {
            let name = (&raw const (*entry).d_name).cast::<c_char>();
            (name, libc::strnlen(name, NAME_MAX as usize + 1))
        };
        if length == 0 || length > NAME_MAX as usize {
            return Err(libc::ENAMETOOLONG);
        }
        // SAFETY: the bytes before the NUL are initialized and live until the
        // next call on this stream; cstring copies them.
        cstring(unsafe { slice::from_raw_parts(name.cast::<u8>(), length) }).map(Some)
    }
}
impl Drop for Directory {
    fn drop(&mut self) {
        // SAFETY: owns the directory stream and its transferred descriptor once.
        unsafe {
            libc::closedir(self.native.as_ptr());
        }
    }
}
// Fallible bounded metadata buffer; used only inside the Rust server.
pub(crate) struct Buffer {
    bytes: *mut u8,
    capacity: usize,
    used: usize,
}
impl Buffer {
    pub(crate) fn as_slice(&self) -> &[u8] {
        // SAFETY: append/readlink initialize used bytes; the buffer owns the allocation.
        unsafe { slice::from_raw_parts(self.bytes, self.used) }
    }

    fn new(capacity: usize) -> Result<Self> {
        // SAFETY: nonzero bounded allocation, no initialized Rust slice is made.
        let bytes = unsafe { libc::malloc(capacity) }.cast::<u8>();
        if bytes.is_null() {
            return Err(libc::ENOMEM);
        }
        Ok(Self {
            bytes,
            capacity,
            used: 0,
        })
    }
    fn append(&mut self, bytes: &[u8]) -> Result<()> {
        let end = self.used.checked_add(bytes.len()).ok_or(libc::EOVERFLOW)?;
        if end > TLShareMaximumDirectoryBytes as usize {
            return Err(libc::EOVERFLOW);
        }
        if end > self.capacity {
            let next = end
                .next_power_of_two()
                .min(TLShareMaximumDirectoryBytes as usize);
            // SAFETY: sole malloc owner; retain the old allocation on failure.
            let grown = unsafe { libc::realloc(self.bytes.cast(), next) }.cast::<u8>();
            if grown.is_null() {
                return Err(libc::ENOMEM);
            }
            self.bytes = grown;
            self.capacity = next;
        }
        // SAFETY: bounded unused destination, disjoint initialized source.
        unsafe {
            ptr::copy_nonoverlapping(bytes.as_ptr(), self.bytes.add(self.used), bytes.len());
        }
        self.used = end;
        Ok(())
    }
}
impl Drop for Buffer {
    fn drop(&mut self) {
        // SAFETY: sole malloc allocation, retained until this buffer is dropped.
        unsafe {
            libc::free(self.bytes.cast());
        }
    }
}
impl Session {
    pub(crate) fn generation(&self) -> u64 {
        self.generation.load(Ordering::SeqCst)
    }
    pub(crate) fn truncate_item(&self, handle: u64, path: &[u8], size: u64) -> Result<Item> {
        self.require_write()?;
        if size > i64::MAX as u64 {
            return Err(libc::EINVAL);
        }
        let fd = if handle != 0 {
            self.duplicate(handle, true)?
        } else {
            self.open_path(path, libc::O_WRONLY)?
        };
        self.truncate(fd, size)
    }
    pub(crate) fn synchronize(&self, handle: u64, path: &[u8]) -> Result<()> {
        let fd = if handle != 0 {
            self.duplicate(handle, false)?
        } else {
            self.open_path(path, libc::O_RDONLY)?
        };
        // SAFETY: owned descriptor remains open through synchronization.
        status(unsafe { libc::fsync(fd.as_raw_fd()) })
    }
}
impl Session {
    fn stat_at(&self, parent: RawFd, name: &CStr) -> Result<Stat> {
        let value = stat_fd(parent, Some(name))?;
        if value.device != self.device {
            return Err(libc::EXDEV);
        }
        value.validate()?;
        Ok(value)
    }
    fn parent(&self, path: &[u8]) -> Result<(OwnedFd, CString)> {
        parent(
            self.root.as_raw_fd(),
            self.device,
            path,
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        )
    }
    pub(crate) fn stat(&self, path: &[u8]) -> Result<Item> {
        if path.is_empty() {
            let value = stat_fd(self.root.as_raw_fd(), None)?;
            value.validate()?;
            return Ok(value.item(value.inode));
        }
        let (parent, name) = self.parent(path)?;
        let parent_info = stat_fd(parent.as_raw_fd(), None)?;
        Ok(self
            .stat_at(parent.as_raw_fd(), &name)?
            .item(parent_info.inode))
    }
    fn open_path(&self, path: &[u8], flags: c_int) -> Result<OwnedFd> {
        let flags = flags | libc::O_NONBLOCK | libc::O_NOFOLLOW | libc::O_CLOEXEC;
        if path.is_empty() {
            return open(self.root.as_raw_fd(), c".", flags, 0);
        }
        let (parent, name) = self.parent(path)?;
        let before = self.stat_at(parent.as_raw_fd(), &name)?;
        let descriptor = open(parent.as_raw_fd(), &name, flags, 0)?;
        let after = stat_fd(descriptor.as_raw_fd(), None)?;
        after.validate()?;
        if after.device != self.device {
            return Err(libc::EXDEV);
        }
        if before.device != after.device || before.inode != after.inode {
            return Err(libc::ESTALE);
        }
        Ok(descriptor)
    }
    /// Advances the generation and returns the value this call produced.
    fn advance(&self) -> u64 {
        let next = |v| if v == u64::MAX { 1 } else { v + 1 };
        let mut current = self.generation.load(Ordering::SeqCst);
        loop {
            match self.generation.compare_exchange_weak(
                current,
                next(current),
                Ordering::SeqCst,
                Ordering::SeqCst,
            ) {
                Ok(_) => return next(current),
                Err(actual) => current = actual,
            }
        }
    }
    fn require_write(&self) -> Result<()> {
        if self.writable {
            Ok(())
        } else {
            Err(libc::EROFS)
        }
    }
    /// The item at `path` and the name its directory holds it under, which a
    /// listing shows: the volume finds the item for any spelling it matches,
    /// and a request may spell the name in another case or Unicode form. The
    /// root has no name.
    pub(crate) fn lookup(&self, path: &[u8]) -> Result<(Item, CString)> {
        if path.is_empty() {
            return Ok((self.stat(path)?, CString::default()));
        }
        let (parent, name) = self.parent(path)?;
        let directory = stat_fd(parent.as_raw_fd(), None)?.inode;
        let value = self.stat_at(parent.as_raw_fd(), &name)?;
        let spelling = match self.reported_spelling(&parent, &name, value.inode, directory)? {
            Some(spelling) => spelling,
            None => self.listed_spelling(&parent, &name, value.inode)?,
        };
        Ok((value.item(directory), spelling))
    }
    /// The spelling APFS reports for `name` in `parent`: one call, whatever
    /// the directory's size, names the entry the volume matched as the
    /// directory holds it. None on any other volume, which may answer with
    /// the spelling the request used, and None when the report is of another
    /// directory or its spelling does not match `name` under the comparison
    /// a scan applies; the scan then decides. A name that now finds an item
    /// on another device is EXDEV, and one that finds another item ESTALE.
    fn reported_spelling(
        &self,
        parent: &OwnedFd,
        name: &CStr,
        inode: u64,
        directory: u64,
    ) -> Result<Option<CString>> {
        if !self.apfs {
            return Ok(None);
        }
        let Some(spelled) = spelled_at(parent.as_raw_fd(), name)? else {
            return Ok(None);
        };
        if spelled.device != self.device {
            return Err(libc::EXDEV);
        }
        if spelled.inode != inode {
            return Err(libc::ESTALE);
        }
        let matched = spelled.directory == directory
            && (spelled.name.as_bytes() == name.to_bytes()
                || names_match(&spelled.name, name, case_sensitive(parent.as_raw_fd())?));
        Ok(matched.then_some(spelled.name))
    }
    /// The spelling of `name` among the entries of `parent`: the entry
    /// spelled exactly `name`, or else the one entry that matches it under
    /// CoreFoundation's comparison, either holding the item `inode`. Several
    /// matching entries, or none, are ESTALE.
    fn listed_spelling(&self, parent: &OwnedFd, name: &CStr, inode: u64) -> Result<CString> {
        let sensitive = case_sensitive(parent.as_raw_fd())?;
        // A new open file description keeps directory cursors independent of
        // the pinned root and all other sessions. dup alone does not do that.
        let directory = Directory::new(open(
            parent.as_raw_fd(),
            c".",
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC,
            0,
        )?)?;
        let mut matched = None;
        let mut matches = 0u8;
        while let Some(entry) = directory.next()? {
            let bytes = entry.as_bytes();
            if bytes == b"." || bytes == b".." {
                continue;
            }
            let exact = bytes == name.to_bytes();
            if !exact && !names_match(&entry, name, sensitive) {
                continue;
            }
            if self.stat_at(directory.fd, &entry)?.inode != inode {
                if exact {
                    return Err(libc::ESTALE);
                }
                continue;
            }
            if exact {
                return Ok(entry);
            }
            matches = (matches + 1).min(2);
            matched.get_or_insert(entry);
        }
        match matched {
            Some(entry) if matches == 1 => Ok(entry),
            _ => Err(libc::ESTALE),
        }
    }
    pub(crate) fn list(&self, path: &[u8], expected: u64) -> Result<(Buffer, u64, Item)> {
        if expected != 0 && expected != self.generation.load(Ordering::SeqCst) {
            return Err(libc::ESTALE);
        }
        let directory = Directory::new(self.open_path(path, libc::O_RDONLY | libc::O_DIRECTORY)?)?;
        let parent = stat_fd(directory.fd, None)?;
        let mut output = Buffer::new(4096)?;
        while let Some(name) = directory.next()? {
            let bytes = name.as_bytes();
            if bytes == b"." || bytes == b".." {
                continue;
            }
            // An entry the share does not serve is left out and its siblings
            // stay listed: a mounted child, a FIFO, socket or device the
            // protocol has no type for, or one removed since readdir named
            // it. A request that names it still fails.
            let value = match stat_fd(directory.fd, Some(&name)) {
                Ok(value) if value.device == self.device && value.validate().is_ok() => value,
                Ok(_) | Err(libc::ENOENT) => continue,
                Err(error) => return Err(error),
            };
            let item = value.item(parent.inode);
            let mut wire = [0u8; 80];
            if output.used > TLShareMaximumDirectoryBytes as usize - wire.len() - bytes.len() {
                return Err(libc::EOVERFLOW);
            }
            for (index, value) in [
                TLShareDirectoryMagic as u32,
                item.kind,
                item.mode,
                bytes.len() as u32,
                item.uid,
                item.gid,
                item.links,
                0,
            ]
            .into_iter()
            .enumerate()
            {
                wire[index * 4..index * 4 + 4].copy_from_slice(&value.to_be_bytes());
            }
            for (index, value) in [
                item.size,
                item.allocated,
                item.inode,
                item.parent,
                item.seconds as u64,
            ]
            .into_iter()
            .enumerate()
            {
                wire[32 + index * 8..40 + index * 8].copy_from_slice(&value.to_be_bytes());
            }
            wire[72..76].copy_from_slice(&item.nanos.to_be_bytes());
            output.append(&wire)?;
            output.append(bytes)?;
        }
        Ok((
            output,
            self.generation.load(Ordering::SeqCst),
            parent.item(0),
        ))
    }
    /// Creates the file at `path` with the permission bits of `mode`, 0
    /// included, and keeps it open for reading and writing as a writable
    /// handle: the creator's, as open(2) with O_CREAT hands its caller a
    /// descriptor whatever the new file's mode. A full handle table refuses
    /// the creation before the file exists. A failure once it exists closes
    /// the descriptor and leaves the file.
    pub(crate) fn create_file(&self, path: &[u8], mode: u32) -> Result<(u64, Item)> {
        self.require_write()?;
        let (parent, name) = self.parent(path)?;
        let directory = stat_fd(parent.as_raw_fd(), None)?.inode;
        let mut state = self.state.lock().unwrap();
        let slot = state.free()?;
        let descriptor = open(
            parent.as_raw_fd(),
            &name,
            libc::O_RDWR | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW | libc::O_CLOEXEC,
            mode & 0o777,
        )?;
        self.advance();
        let value = stat_fd(descriptor.as_raw_fd(), None)?;
        if value.device != self.device {
            return Err(libc::EXDEV);
        }
        value.validate()?;
        Ok((state.insert(slot, descriptor, true), value.item(directory)))
    }
    /// Creates the folder at `path` with the permission bits of `mode`, 0
    /// included.
    pub(crate) fn create_directory(&self, path: &[u8], mode: u32) -> Result<Item> {
        let (parent, name) = self.parent(path)?;
        // SAFETY: live parent and terminated final component; Darwin mode_t.
        status(unsafe {
            libc::mkdirat(
                parent.as_raw_fd(),
                name.as_ptr(),
                (mode & 0o777) as libc::mode_t,
            )
        })?;
        self.advance();
        self.stat(path)
    }
    pub(crate) fn symlink(&self, path: &[u8], contents: &[u8]) -> Result<Item> {
        let contents = cstring(contents)?;
        let (parent, name) = self.parent(path)?;
        // SAFETY: terminated strings and borrowed confined directory descriptor.
        status(unsafe { libc::symlinkat(contents.as_ptr(), parent.as_raw_fd(), name.as_ptr()) })?;
        let item = self.stat(path)?;
        self.advance();
        Ok(item)
    }
    pub(crate) fn readlink(&self, path: &[u8]) -> Result<(Buffer, Item)> {
        let (parent, name) = self.parent(path)?;
        let value = self.stat_at(parent.as_raw_fd(), &name)?;
        if value.kind() != libc::S_IFLNK {
            return Err(libc::EINVAL);
        }
        let mut bytes = Buffer::new(TLShareMaximumSymlinkBytes as usize + 1)?;
        // SAFETY: bounded uninitialized output; readlink initializes count bytes.
        let count = unsafe {
            libc::readlinkat(
                parent.as_raw_fd(),
                name.as_ptr(),
                bytes.bytes.cast(),
                bytes.capacity,
            )
        };
        if count <= 0 {
            return Err(if count == 0 { libc::EIO } else { errno().0 });
        }
        if count as u64 > TLShareMaximumSymlinkBytes as u64 {
            return Err(libc::ENAMETOOLONG);
        }
        bytes.used = count as usize;
        Ok((bytes, value.item(0)))
    }
    pub(crate) fn remove(&self, path: &[u8], directory: bool) -> Result<()> {
        let (parent, name) = self.parent(path)?;
        let value = self.stat_at(parent.as_raw_fd(), &name)?;
        if directory != (value.kind() == libc::S_IFDIR) {
            return Err(if directory {
                libc::ENOTDIR
            } else {
                libc::EISDIR
            });
        }
        // SAFETY: terminated component relative to a confined live parent.
        status(unsafe {
            libc::unlinkat(
                parent.as_raw_fd(),
                name.as_ptr(),
                if directory { libc::AT_REMOVEDIR } else { 0 },
            )
        })?;
        self.advance();
        Ok(())
    }
    pub(crate) fn rename(&self, source: &[u8], destination: &[u8], replace: bool) -> Result<Item> {
        let (from, name) = self.parent(source)?;
        let (to, target) = self.parent(destination)?;
        self.stat_at(from.as_raw_fd(), &name)?;
        if replace {
            match self.stat_at(to.as_raw_fd(), &target) {
                Ok(_) | Err(libc::ENOENT) => (),
                Err(e) => return Err(e),
            }
            // SAFETY: confined parents and live terminated components.
            status(unsafe {
                libc::renameat(
                    from.as_raw_fd(),
                    name.as_ptr(),
                    to.as_raw_fd(),
                    target.as_ptr(),
                )
            })?;
        } else {
            // SAFETY: same descriptors/strings; RENAME_EXCL enforces exclusion.
            status(unsafe {
                libc::renameatx_np(
                    from.as_raw_fd(),
                    name.as_ptr(),
                    to.as_raw_fd(),
                    target.as_ptr(),
                    libc::RENAME_EXCL,
                )
            })?;
        }
        let item = self.stat(destination)?;
        self.advance();
        Ok(item)
    }
    fn truncate(&self, descriptor: OwnedFd, size: u64) -> Result<Item> {
        // SAFETY: live writable descriptor; caller bounds size to i64::MAX.
        status(unsafe { libc::ftruncate(descriptor.as_raw_fd(), size as i64) })?;
        let item = stat_fd(descriptor.as_raw_fd(), None)?.item(0);
        self.advance();
        Ok(item)
    }
    pub(crate) fn open_handle(&self, path: &[u8], modes: u32) -> Result<(u64, Item)> {
        if modes as u64 & TLShareRequestFlagOpenWrite as u64 != 0 {
            self.require_write()?;
        }
        if modes as u64 & (TLShareRequestFlagOpenRead | TLShareRequestFlagOpenWrite) as u64 == 0 {
            return Err(libc::EINVAL);
        }
        let mut state = self.state.lock().unwrap();
        let slot = state.free()?;
        let writable = modes as u64 & TLShareRequestFlagOpenWrite as u64 != 0;
        let descriptor = self.open_path(
            path,
            if writable {
                libc::O_RDWR
            } else {
                libc::O_RDONLY
            },
        )?;
        let item = stat_fd(descriptor.as_raw_fd(), None)?.item(0);
        Ok((state.insert(slot, descriptor, writable), item))
    }
    pub(crate) fn duplicate(&self, handle: u64, writing: bool) -> Result<OwnedFd> {
        let state = self.state.lock().unwrap();
        let entry = state
            .handles
            .iter()
            .flatten()
            .find(|h| h.value == handle)
            .ok_or(libc::EBADF)?;
        if writing && !entry.writable {
            return Err(libc::EACCES);
        }
        duplicate(entry.descriptor.as_raw_fd())
    }
    /// Snapshot bounded read handles while the server holds its authority
    /// lock. This performs only descriptor duplication, not filesystem I/O.
    pub(crate) fn read_descriptors(&self, handles: &[u64]) -> Result<Vec<OwnedFd>> {
        if handles.is_empty() || handles.len() > TLShareReadBatchMaximum as usize {
            return Err(libc::EINVAL);
        }
        let state = self.state.lock().unwrap();
        handles
            .iter()
            .map(|handle| {
                let entry = state
                    .handles
                    .iter()
                    .flatten()
                    .find(|entry| entry.value == *handle)
                    .ok_or(libc::EBADF)?;
                duplicate(entry.descriptor.as_raw_fd())
            })
            .collect()
    }
    /// The device whose reads take advice (read_advice.rs): the share's,
    /// when it is APFS, where advice was measured. Every file the share
    /// opens is on it (open_path).
    pub(crate) fn advised_device(&self) -> Option<u64> {
        self.apfs.then_some(self.device)
    }
    pub(crate) fn read_descriptor_item(&self, descriptor: &OwnedFd) -> Result<Item> {
        Ok(stat_fd(descriptor.as_raw_fd(), None)?.item(0))
    }
    pub(crate) fn handle_stat(&self, handle: u64) -> Result<Item> {
        let state = self.state.lock().unwrap();
        let entry = state
            .handles
            .iter()
            .flatten()
            .find(|h| h.value == handle)
            .ok_or(libc::EBADF)?;
        Ok(stat_fd(entry.descriptor.as_raw_fd(), None)?.item(0))
    }
    /// A committed write's attributes and the generation it produced. The
    /// stat and the advance share one critical section, so of several lanes
    /// committing one file, the highest generation carries the latest stat.
    pub(crate) fn commit_stat(&self, handle: u64) -> Result<(Item, u64)> {
        let state = self.state.lock().unwrap();
        let entry = state
            .handles
            .iter()
            .flatten()
            .find(|h| h.value == handle)
            .ok_or(libc::EBADF)?;
        if !entry.writable {
            return Err(libc::EACCES);
        }
        let item = stat_fd(entry.descriptor.as_raw_fd(), None)?.item(0);
        Ok((item, self.advance()))
    }
    pub(crate) fn close_handle(&self, handle: u64) -> Result<()> {
        let mut state = self.state.lock().unwrap();
        let entry = state
            .handles
            .iter_mut()
            .find(|h| h.as_ref().is_some_and(|h| h.value == handle))
            .ok_or(libc::EBADF)?;
        let descriptor = entry.take().unwrap().descriptor.into_raw_fd();
        // SAFETY: consumes descriptor exactly once, even when close reports an
        // error. Retrying close could close a reused descriptor number.
        status(unsafe { libc::close(descriptor) })
    }
    pub(crate) fn space(&self) -> Result<Space> {
        let (blocks, available, block_size) = blocks(self.root.as_raw_fd())?;
        let sensitive = case_sensitive(self.root.as_raw_fd())?;
        if conf(self.root.as_raw_fd(), libc::_PC_CASE_PRESERVING).ok() != Some(1) {
            return Err(libc::ENOTSUP);
        }
        Ok(Space {
            total: blocks.wrapping_mul(block_size),
            free: available.wrapping_mul(block_size),
            block: block_size,
            case_format: if sensitive {
                TLShareCaseSensitive as u64
            } else {
                TLShareCaseInsensitivePreserving as u64
            } as u32,
        })
    }
}

impl Session {
    pub(crate) fn new(root: c_int, writable: bool, seed: u64) -> Result<Self> {
        let root = duplicate(root)?;
        let value = stat_fd(root.as_raw_fd(), None)?;
        if value.kind() != libc::S_IFDIR {
            return Err(libc::ENOTDIR);
        }
        let kind = volume(root.as_raw_fd())?.f_fstypename.map(|c| c as u8);
        let apfs = CStr::from_bytes_until_nul(&kind) == Ok(c"apfs");
        Ok(Session {
            root,
            device: value.device,
            apfs,
            writable,
            generation: AtomicU64::new(1),
            state: Mutex::new(State {
                next: if seed == 0 { 1 } else { seed },
                handles: std::array::from_fn(|_| None),
            }),
        })
    }
}
/// Starts writing a file's dirty pages to disk without waiting for them
/// (`F_FLUSH_DATA`, an `fsync` with `MNT_NOWAIT`). Concurrent writers into
/// disjoint ranges of one file can stop the kernel's background write-behind
/// for it, leaving every page dirty until an `fsync` writes them all. Best
/// effort: Synchronize still fsyncs the file and reports its error.
pub(crate) fn start_writeback(descriptor: &OwnedFd) {
    // SAFETY: borrowed live descriptor; F_FLUSH_DATA takes no argument.
    let _ = unsafe { libc::fcntl(descriptor.as_raw_fd(), F_FLUSH_DATA) };
}
pub(crate) fn is_mutation(operation: u32) -> bool {
    let operation = operation as u64;
    (TLShareOperationCreateFile as u64..=TLShareOperationTruncate as u64).contains(&operation)
        || operation == TLShareOperationWrite as u64
        || operation == TLShareOperationCreateSymlink as u64
}

#[cfg(test)]
#[path = "filesystem_tests.rs"]
mod tests;
