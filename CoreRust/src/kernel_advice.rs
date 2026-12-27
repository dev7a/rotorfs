//! Kernel read-ahead for a serialized mapped or buffered scan of a read-only
//! file on an RDMA mount.
//!
//! XNU's `POSIX_MADV_WILLNEED` and sequential page faults drive FSKit one
//! 1 MiB callback at a time, and `POSIX_MADV_WILLNEED` marks page 0 of every
//! 1 MiB cluster `VM_PAGE_QUERY_PAGE_SPECULATIVE`. When the Agent populates
//! upcoming pages asynchronously with `F_RDADVISE`, XNU marks every advised
//! page speculative until a real foreground consumer (`POSIX_MADV_WILLNEED`,
//! mapped page fault, or buffered read) consumes it and clears the speculative
//! bit.
//!
//! The extension publishes one start hint after 64 consecutive page-aligned
//! 1 MiB serial reads of a file that is not open for writing, has no buffered or
//! unsynchronized writes, and is not being revoked. It withdraws immediately on
//! any write open, write, truncation, rename, removal, seek, competing file,
//! close, handover, or content change. The Agent always opens strictly
//! read-only, verifies that the preceding cluster is resident and
//! non-speculative (rejecting `F_NOCACHE` and dirty pages), then paces small
//! 4 MiB `F_RDADVISE` chunks up to 16 MiB ahead of foreground consumption
//! proved by `mach_vm_page_range_query`. Because `F_RDADVISE` alone never
//! clears the speculative bit, an application that stops or switches to a
//! sparse stride cannot trigger a self-sustaining read-ahead loop.
use crate::{
    clock, oslog, protocol, read_advice,
    region::{Advice, Region},
    setting::Setting,
};
use std::{
    ffi::{CStr, CString, c_char, c_int, c_uint, c_void},
    fs::{File, OpenOptions},
    io,
    os::{
        fd::{AsFd, AsRawFd, BorrowedFd, FromRawFd},
        unix::{
            ffi::OsStrExt,
            fs::{FileExt, MetadataExt, OpenOptionsExt},
        },
    },
    ptr,
    sync::{
        Arc, Mutex, PoisonError, Weak,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};

const MIB: u64 = protocol::TLSharePayloadBytes as u64;
const PAGE_ALIGN: u64 = 4096;
const START: u64 = 64 * MIB;
const CHUNK: u64 = 4 * MIB;
const LEAD: u64 = 16 * MIB;
const STEP: u64 = 4 * MIB;
const BACK_SLACK: u64 = 32 * MIB;
const FORWARD_SLACK: u64 = 64 * MIB;
const DESPEC_AFTER: u64 = 64 * MIB;
const DESPEC_EXTRA: u64 = 4 * MIB;
const MAX_PRE_RESIDENT_SKIP: u64 = 64 * MIB;
const WINDOW_ALIGN: u64 = 64 * MIB;
const WINDOW_BYTES: u64 = 256 * MIB;
const MAX_AGE_NS: u64 = 50_000_000;
const TRACK_IDLE: Duration = Duration::from_millis(30);
const ACTIVE_IDLE: Duration = Duration::from_millis(150);
const POLL_SLEEP_MIN: Duration = Duration::from_micros(25);
const POLL_SLEEP_MAX: Duration = Duration::from_millis(2);
const STALL_SETTLED: Duration = Duration::from_millis(40);
const STALL_HARD: Duration = Duration::from_millis(500);
const UNBUFFERED_COOLDOWN: Duration = Duration::from_secs(1);

// Darwin <mach/vm_statistics.h> page disposition flags returned by
// mach_vm_page_range_query.
const VM_PAGE_QUERY_PAGE_PRESENT: c_int = 0x0001;
const VM_PAGE_QUERY_PAGE_DIRTY: c_int = 0x0008;
const VM_PAGE_QUERY_PAGE_SPECULATIVE: c_int = 0x0040;
const PAGE_STATE_MASK: c_int =
    VM_PAGE_QUERY_PAGE_PRESENT | VM_PAGE_QUERY_PAGE_DIRTY | VM_PAGE_QUERY_PAGE_SPECULATIVE;
const PAGE_CONSUMED: c_int = VM_PAGE_QUERY_PAGE_PRESENT;
const PAGE_SPECULATIVE_SETTLED: c_int = VM_PAGE_QUERY_PAGE_PRESENT | VM_PAGE_QUERY_PAGE_SPECULATIVE;
const KERN_SUCCESS: c_int = 0;

unsafe extern "C" {
    static mach_task_self_: u32;
    fn mach_vm_page_range_query(
        target_map: u32,
        address: u64,
        size: u64,
        dispositions: u64,
        dispositions_count: *mut u64,
    ) -> c_int;
    fn pthread_set_qos_class_self_np(qos_class: c_uint, relative_priority: c_int) -> c_int;
}

/// One candidate per volume. With competing streams leave scheduling to
/// the normal lane workers. A handle change starts the evidence over.
#[derive(Default)]
pub(crate) struct Scan {
    owner: Option<(u64, u64)>,
    next: u64,
    needed: u64,
    active: bool,
    frontier: u64,
    serial_streak: u64,
    last: Option<Instant>,
}

#[derive(Debug, PartialEq)]
pub(crate) enum Action {
    None,
    Withdraw,
    Issue,
}

impl Scan {
    pub(crate) fn engaged(&self) -> bool {
        self.owner.is_some()
    }

    pub(crate) fn reset(&mut self, file: Option<u64>) -> Action {
        if file.is_some_and(|id| self.owner.is_none_or(|(owner, _)| owner != id)) {
            return Action::None;
        }
        let active = self.active;
        *self = Self::default();
        if active {
            Action::Withdraw
        } else {
            Action::None
        }
    }

    fn begin_track(&mut self, owner: (u64, u64), end: u64, now: Instant) {
        self.owner = Some(owner);
        self.next = end;
        self.needed = START - MIB;
        self.active = false;
        self.frontier = 0;
        self.serial_streak = 0;
        self.last = Some(now);
    }

    /// Called only for successful 1 MiB callbacks; an offset that is not
    /// page-aligned resets the scan. Triggers once after 64 consecutive serial
    /// clusters, then stays active while callbacks of the same file advance
    /// within the active window. If the Agent stopped (e.g. transient pause or
    /// pressure) and 64 contiguous serial clusters arrive again, re-issues a
    /// fresh start hint. `now` is when the callback finished, which the idle
    /// limits measure gaps against.
    pub(crate) fn observe(
        &mut self,
        owner: (u64, u64),
        offset: u64,
        size: u64,
        serial: bool,
        now: Instant,
    ) -> Action {
        let Some(end) = offset.checked_add(MIB).filter(|&end| end <= size) else {
            return self.reset(None);
        };
        if !offset.is_multiple_of(PAGE_ALIGN) {
            return self.reset(None);
        }
        if self.active {
            if self
                .last
                .is_some_and(|last| now.saturating_duration_since(last) > ACTIVE_IDLE)
            {
                let action = self.reset(None);
                if serial {
                    self.begin_track(owner, end, now);
                }
                return action;
            }
            let low = self.frontier.saturating_sub(BACK_SLACK);
            let high = self.frontier.saturating_add(FORWARD_SLACK);
            if self.owner == Some(owner) && offset >= low && end <= high {
                self.last = Some(now);
                if end > self.frontier {
                    self.frontier = end;
                }
                if serial {
                    if self.next == offset {
                        self.next = end;
                        self.serial_streak += MIB;
                    } else {
                        self.next = end;
                        self.serial_streak = MIB;
                    }
                    if self.serial_streak >= START && size.saturating_sub(end) >= MIB {
                        self.serial_streak = 0;
                        self.frontier = end;
                        return Action::Issue;
                    }
                } else {
                    self.serial_streak = 0;
                }
                return Action::None;
            }
            let action = self.reset(None);
            if serial {
                self.begin_track(owner, end, now);
            }
            return action;
        }
        if !serial {
            return self.reset(None);
        }
        if self
            .last
            .is_some_and(|last| now.saturating_duration_since(last) > TRACK_IDLE)
            || self.owner != Some(owner)
            || self.next != offset
        {
            self.begin_track(owner, end, now);
            return Action::None;
        }
        self.next = end;
        self.last = Some(now);
        self.needed -= MIB;
        if self.needed == 0 {
            if size.saturating_sub(end) < MIB {
                return self.reset(None);
            }
            self.active = true;
            self.frontier = end;
            self.serial_streak = 0;
            Action::Issue
        } else {
            Action::None
        }
    }
}

// Darwin's <sys/fcntl.h>, not in the pinned libc crate. The path is
// independently checked as relative, including every component.
const O_RESOLVE_BENEATH: i32 = 0x1000;
const FLAGS: i32 = libc::O_CLOEXEC | libc::O_NOFOLLOW_ANY | libc::O_NONBLOCK;

struct Mount {
    path: CString,
    source: CString,
}
fn matches(field: &[c_char], expected: &[u8]) -> bool {
    field.get(expected.len()) == Some(&0) && field.iter().zip(expected).all(|(&a, &b)| a as u8 == b)
}
impl Mount {
    fn verify_statfs(&self, fs: &libc::statfs) -> io::Result<()> {
        if !matches(&fs.f_fstypename, b"rotorfs")
            || !matches(&fs.f_mntfromname, self.source.to_bytes())
            || !matches(&fs.f_mntonname, self.path.to_bytes())
        {
            return Err(io::Error::from_raw_os_error(libc::ESTALE));
        }
        Ok(())
    }

    fn verify(&self, fd: &File) -> io::Result<()> {
        let mut info = std::mem::MaybeUninit::<libc::statfs>::uninit();
        // SAFETY: fd stays open and info has room for one statfs.
        if unsafe { libc::fstatfs(fd.as_raw_fd(), info.as_mut_ptr()) } != 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: fstatfs succeeded.
        let fs = unsafe { info.assume_init() };
        self.verify_statfs(&fs)
    }

    fn verify_path(&self) -> io::Result<()> {
        let mut info = std::mem::MaybeUninit::<libc::statfs>::uninit();
        // SAFETY: self.path is NUL-terminated and info has room for one statfs.
        if unsafe { libc::statfs(self.path.as_ptr(), info.as_mut_ptr()) } != 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: statfs succeeded.
        let fs = unsafe { info.assume_init() };
        self.verify_statfs(&fs)
    }

    fn root(&self) -> io::Result<File> {
        // Pre-verify mount identity by path to avoid opening an already-replaced
        // mount point; `self.verify(&root)` below closes the statfs-to-open race.
        self.verify_path()?;
        let root = OpenOptions::new()
            .read(true)
            .custom_flags(FLAGS | libc::O_DIRECTORY)
            .open(std::ffi::OsStr::from_bytes(self.path.to_bytes()))?;
        self.verify(&root)?;
        Ok(root)
    }

    fn open(&self, hint: &Advice, device: u64) -> io::Result<File> {
        if !protocol::relative_path(hint.path.as_bytes(), false) {
            return Err(io::Error::from_raw_os_error(libc::EINVAL));
        }
        let root = self.root()?;
        let file = open_in_root(&root, hint, device)?;
        self.verify(&file)?;
        Ok(file)
    }
}

fn verify_file_meta(stat: &std::fs::Metadata, hint: &Advice, device: u64) -> io::Result<()> {
    if !stat.is_file() || stat.dev() != device || stat.ino() != hint.file || stat.len() != hint.size
    {
        return Err(io::Error::from_raw_os_error(libc::ESTALE));
    }
    Ok(())
}

fn open_in_root(root: &File, hint: &Advice, device: u64) -> io::Result<File> {
    if !protocol::relative_path(hint.path.as_bytes(), false) {
        return Err(io::Error::from_raw_os_error(libc::EINVAL));
    }
    if root.metadata()?.dev() != device {
        return Err(io::Error::from_raw_os_error(libc::ESTALE));
    }
    let name = CString::new(hint.path.as_bytes())?;
    // SAFETY: live directory, terminated name, read-only without creation.
    let fd = unsafe {
        libc::openat(
            root.as_raw_fd(),
            name.as_ptr(),
            libc::O_RDONLY | FLAGS | O_RESOLVE_BENEATH,
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: openat returned a new descriptor, now owned by file.
    let file = unsafe { File::from_raw_fd(fd) };
    verify_file_meta(&file.metadata()?, hint, device)?;
    Ok(file)
}

/// Sliding read-only `mmap` window used solely for `mach_vm_page_range_query`.
/// No byte of the mapping is ever dereferenced, so it adds no physical memory
/// pressure and never triggers a demand page fault.
struct Window<'a> {
    fd: BorrowedFd<'a>,
    file_size: u64,
    page: u64,
    base: u64,
    len: usize,
    ptr: *mut c_void,
}

impl<'a> Window<'a> {
    fn new(file: &'a File, file_size: u64) -> Option<Self> {
        // SAFETY: system page size query with no memory arguments.
        let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
        if !matches!(page, 4096 | 16384) {
            return None;
        }
        Some(Self {
            fd: file.as_fd(),
            file_size,
            page: page as u64,
            base: 0,
            len: 0,
            ptr: ptr::null_mut(),
        })
    }

    fn unmap(&mut self) {
        if !self.ptr.is_null() {
            // SAFETY: ptr and len were returned by a matching successful mmap.
            unsafe { libc::munmap(self.ptr, self.len) };
            self.ptr = ptr::null_mut();
            self.len = 0;
        }
    }

    fn ensure(&mut self, offset: u64, need: u64) -> Option<u64> {
        let end = offset.checked_add(need)?;
        if offset >= self.file_size || need == 0 {
            return None;
        }
        if !self.ptr.is_null()
            && offset >= self.base
            && end <= self.base.saturating_add(self.len as u64)
        {
            return Some((self.ptr as u64).wrapping_add(offset - self.base));
        }
        self.unmap();
        let aligned = offset - (offset % WINDOW_ALIGN);
        let available = self.file_size.checked_sub(aligned)?;
        if available == 0 {
            return None;
        }
        let raw_len = available.min(WINDOW_BYTES);
        let mapped_len = raw_len.div_ceil(self.page).checked_mul(self.page)?;
        let len = usize::try_from(mapped_len).ok()?;
        if end > aligned.saturating_add(mapped_len) {
            return None;
        }
        // SAFETY: valid open read-only descriptor and page-aligned in-file
        // offset; no reference into the mapping is ever formed.
        let ptr = unsafe {
            libc::mmap(
                ptr::null_mut(),
                len,
                libc::PROT_READ,
                libc::MAP_SHARED,
                self.fd.as_raw_fd(),
                aligned as libc::off_t,
            )
        };
        if ptr == libc::MAP_FAILED {
            return None;
        }
        self.base = aligned;
        self.len = len;
        self.ptr = ptr;
        Some((self.ptr as u64).wrapping_add(offset - self.base))
    }

    fn query_page(&mut self, offset: u64) -> Option<c_int> {
        if !offset.is_multiple_of(self.page) || offset >= self.file_size {
            return None;
        }
        let addr = self.ensure(offset, self.page)?;
        let mut disposition: c_int = 0;
        let mut count: u64 = 1;
        // SAFETY: `addr..addr + self.page` lies inside our live mapping in
        // `mach_task_self_`, and `disposition` holds one writable c_int.
        let kr = unsafe {
            mach_vm_page_range_query(
                mach_task_self_,
                addr,
                self.page,
                (&raw mut disposition) as u64,
                &raw mut count,
            )
        };
        (kr == KERN_SUCCESS && count == 1).then_some(disposition)
    }
}

impl Drop for Window<'_> {
    fn drop(&mut self) {
        self.unmap();
    }
}

/// Process-lifetime callback answering whether "Read ahead in large files" is
/// currently enabled in Settings.
pub(crate) type AdviceEnabled = unsafe extern "C" fn() -> bool;

trait LiveSetting {
    fn is_enabled(&mut self, now_secs: f64) -> bool;
}

/// Bridges a contextless process-lifetime `AdviceEnabled` callback into
/// `crate::setting::Setting`, polling at most once a second.
struct AdviceSetting {
    callback: *mut AdviceEnabled,
    setting: Option<Setting>,
}

impl AdviceSetting {
    fn new(read_ahead: Option<AdviceEnabled>) -> Self {
        unsafe extern "C" fn invoke(context: *mut c_void) -> bool {
            // SAFETY: `context` is the heap-allocated `AdviceEnabled` owned by
            // `AdviceSetting` and freed only after `setting` is dropped.
            let callback = unsafe { *(context as *const AdviceEnabled) };
            // SAFETY: caller guarantees the process-lifetime callback is safe
            // to call from any thread.
            unsafe { callback() }
        }
        match read_ahead {
            Some(callback) => {
                let raw = Box::into_raw(Box::new(callback));
                Self {
                    callback: raw,
                    setting: Some(Setting::new(invoke, raw.cast())),
                }
            }
            None => Self {
                callback: ptr::null_mut(),
                setting: None,
            },
        }
    }
}

impl LiveSetting for AdviceSetting {
    fn is_enabled(&mut self, now_secs: f64) -> bool {
        self.setting
            .as_mut()
            .is_none_or(|setting| setting.get(now_secs))
    }
}

impl Drop for AdviceSetting {
    fn drop(&mut self) {
        self.setting = None;
        if !self.callback.is_null() {
            // SAFETY: allocated with `Box::into_raw` in `AdviceSetting::new`,
            // and `self.setting` is already dropped so `invoke` cannot run.
            unsafe { drop(Box::from_raw(self.callback)) };
        }
    }
}

fn is_permanent_errno(code: c_int) -> bool {
    matches!(code, libc::EPERM | libc::EACCES | libc::ENOTSUP)
}

fn is_permanent_io_error(err: &io::Error) -> bool {
    err.raw_os_error().is_some_and(is_permanent_errno)
}

fn classify_open_result<T>(result: io::Result<T>) -> io::Result<Option<T>> {
    match result {
        Ok(value) => Ok(Some(value)),
        Err(err) if is_permanent_io_error(&err) => Err(err),
        Err(_) => Ok(None),
    }
}

fn now_secs() -> f64 {
    now() as f64 / 1e9
}

/// Syncs `region.advice_enable` with the live preference setting. Returns
/// whether kernel read-ahead is currently enabled.
fn sync_enabled(
    region: &Region,
    setting: &mut impl LiveSetting,
    enabled: &mut bool,
    seen: &mut u32,
    at_secs: f64,
) -> bool {
    let want = setting.is_enabled(at_secs);
    if want != *enabled {
        *enabled = want;
        if want {
            *seen = region.advice_sequence();
        }
        region.advice_enable(want);
    }
    want
}

trait ScanIo {
    fn page_size(&self) -> u64;
    fn query_page(&mut self, offset: u64) -> Option<c_int>;
    fn advise(&mut self, offset: u64, length: u64) -> Result<(), c_int>;
    fn touch_page(&mut self, offset: u64);
    fn cancelled(&self) -> bool;
    fn enabled(&mut self) -> bool;
    fn normal_pressure(&self) -> bool;
    fn now(&self) -> Instant;
    fn sleep(&mut self, duration: Duration);
}

struct RealIo<'a> {
    file: &'a File,
    window: Window<'a>,
    region: &'a Region,
    stopped: &'a AtomicBool,
    seq: u32,
    setting: &'a mut AdviceSetting,
}

impl ScanIo for RealIo<'_> {
    fn page_size(&self) -> u64 {
        self.window.page
    }

    fn query_page(&mut self, offset: u64) -> Option<c_int> {
        self.window.query_page(offset)
    }

    fn advise(&mut self, offset: u64, length: u64) -> Result<(), c_int> {
        if read_advice::advise(self.file.as_raw_fd(), offset, length) {
            Ok(())
        } else {
            Err(io::Error::last_os_error().raw_os_error().unwrap_or(0))
        }
    }

    fn touch_page(&mut self, offset: u64) {
        let mut byte = [0u8; 1];
        let _ = self.file.read_at(&mut byte, offset);
    }

    fn cancelled(&self) -> bool {
        cancelled(self.stopped, self.region, self.seq)
    }

    fn enabled(&mut self) -> bool {
        self.setting.is_enabled(now_secs())
    }

    fn normal_pressure(&self) -> bool {
        normal_pressure()
    }

    fn now(&self) -> Instant {
        Instant::now()
    }

    fn sleep(&mut self, duration: Duration) {
        std::thread::sleep(duration);
    }
}

fn page_consumed(io: &mut impl ScanIo, offset: u64) -> bool {
    io.query_page(offset)
        .is_some_and(|disp| (disp & PAGE_STATE_MASK) == PAGE_CONSUMED)
}

fn page_speculative(io: &mut impl ScanIo, offset: u64) -> bool {
    io.query_page(offset)
        .is_some_and(|disp| (disp & PAGE_STATE_MASK) == PAGE_SPECULATIVE_SETTLED)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum BlockState {
    Consumed,
    Speculative,
    Other,
}

/// Inspects `[offset, offset + step)` in a single pass, querying the tail page
/// once so the caller learns whether it is consumed or still speculative
/// without issuing a duplicate `mach_vm_page_range_query`.
fn probe_block(io: &mut impl ScanIo, offset: u64, step: u64) -> BlockState {
    if step < MIB || !step.is_multiple_of(MIB) {
        return BlockState::Other;
    }
    let page = io.page_size();
    let Some(tail_disp) = io.query_page(offset + step - page) else {
        return BlockState::Other;
    };
    let tail_state = tail_disp & PAGE_STATE_MASK;
    if tail_state == PAGE_SPECULATIVE_SETTLED {
        return BlockState::Speculative;
    }
    if tail_state != PAGE_CONSUMED {
        return BlockState::Other;
    }
    let mut sub = 0;
    while sub < step {
        if !page_consumed(io, offset + sub + MIB / 2) {
            return BlockState::Other;
        }
        sub += MIB;
    }
    BlockState::Consumed
}

fn valid_hint(hint: &Advice, now: u64) -> Option<u64> {
    if hint.file == 0
        || hint.size > i64::MAX as u64
        || hint.offset < START
        || !hint.offset.is_multiple_of(PAGE_ALIGN)
        || now.checked_sub(hint.issued_ns)? > MAX_AGE_NS
    {
        return None;
    }
    let remaining = hint.size.checked_sub(hint.offset)?;
    (remaining >= MIB).then_some(remaining)
}

fn normal_pressure() -> bool {
    let mut pressure = 0i32;
    let mut size = size_of::<i32>();
    // SAFETY: read-only system query with one writable i32 and its length.
    let code = unsafe {
        libc::sysctlbyname(
            c"kern.memorystatus_vm_pressure_level".as_ptr(),
            (&raw mut pressure).cast(),
            &mut size,
            ptr::null_mut(),
            0,
        )
    };
    code == 0 && size == size_of::<i32>() && pressure == 1
}

fn now() -> u64 {
    clock::nanoseconds(libc::CLOCK_MONOTONIC_RAW)
}

fn cancelled(stopped: &AtomicBool, region: &Region, seq: u32) -> bool {
    stopped.load(Ordering::Acquire) || region.advice_sequence() != seq || !region.advice_enabled()
}

/// Promotes any still-speculative cluster-head pages left by the initial
/// unassisted 64 MiB trigger (plus a 4 MiB handoff margin) out of XNU's
/// speculative queue via a 1-byte cached `pread`. Only touches pages already
/// confirmed `PRESENT | SPECULATIVE` and `!DIRTY`, avoiding any network I/O.
fn despec_initial_io(io: &mut impl ScanIo, trigger_start: u64, end: u64) {
    let mut pos = trigger_start;
    while pos < end {
        if io.cancelled() || !io.normal_pressure() || !io.enabled() {
            return;
        }
        if page_speculative(io, pos) {
            io.touch_page(pos);
        }
        pos += MIB;
    }
}

/// Drives one scan hint from `hint.offset` toward EOF while foreground
/// consumption keeps clearing `VM_PAGE_QUERY_PAGE_SPECULATIVE` on advised
/// pages. Returns `Ok((calls, buffered))` on normal exit/cancellation, or
/// `Err(errno)` on a permanent permission/support error.
fn drive_scan_io(io: &mut impl ScanIo, hint: &Advice) -> Result<(u64, bool), c_int> {
    if io.cancelled() || !io.enabled() {
        return Ok((0, true));
    }
    let page = io.page_size();
    if !hint.offset.is_multiple_of(page) {
        return Ok((0, true));
    }
    // Verify the completed cluster two MiB behind the trigger frontier reached
    // the client page cache: the callback that published this hint may not have
    // replied to XNU yet, so skip its cluster. F_NOCACHE reads leave PRESENT=0.
    let probe_cluster = hint.offset - 2 * MIB;
    if !page_consumed(io, probe_cluster + MIB / 2) || !page_consumed(io, probe_cluster + MIB - page)
    {
        return Ok((0, false));
    }

    let start = hint.offset;
    let trigger_start = start - START;
    let Some(aligned_start) = start.checked_next_multiple_of(MIB) else {
        return Ok((0, true));
    };
    if aligned_start >= hint.size {
        return Ok((0, true));
    }
    let mut consumed = aligned_start;
    let mut issued = aligned_start;
    let mut calls = 0u64;
    let mut last_progress = io.now();
    let mut last_block_at: Option<Instant> = None;
    let mut avg_per_block: Option<Duration> = None;
    let mut poll_sleep = POLL_SLEEP_MIN;
    let mut settled_since: Option<Instant> = None;
    let mut despec_done = false;
    let mut pressure_tick = 0u32;
    let mut pre_resident_run = 0u64;

    'scan: while issued < hint.size {
        if io.cancelled() || !io.enabled() {
            break;
        }
        if pressure_tick.is_multiple_of(16) && !io.normal_pressure() {
            break;
        }
        pressure_tick = pressure_tick.wrapping_add(1);

        while issued < hint.size && issued < consumed.saturating_add(LEAD) {
            if io.cancelled() || !io.enabled() {
                break 'scan;
            }
            let want = (hint.size - issued).min(CHUNK);
            // Skip chunks whose sampled pages are already non-speculatively
            // resident before advising, and bail out on a long pre-resident
            // run so sparse pre-existing residency cannot drive runaway
            // F_RDADVISE calls without real foreground progress.
            let already_consumed = if want == CHUNK {
                matches!(probe_block(io, issued, want), BlockState::Consumed)
            } else {
                let last_page = (issued + want - 1) & !(page - 1);
                page_consumed(io, last_page)
            };
            if already_consumed {
                pre_resident_run += want;
                issued += want;
                if pre_resident_run >= MAX_PRE_RESIDENT_SKIP {
                    break 'scan;
                }
                continue;
            }
            pre_resident_run = 0;
            if let Err(code) = io.advise(issued, want) {
                if is_permanent_errno(code) {
                    return Err(code);
                }
                break 'scan;
            }
            calls += 1;
            issued += want;
        }
        if issued >= hint.size {
            break;
        }

        let mut blocks_advanced = 0u32;
        let mut boundary_speculative = false;
        while consumed.saturating_add(STEP) <= issued {
            match probe_block(io, consumed, STEP) {
                BlockState::Consumed => {
                    consumed += STEP;
                    blocks_advanced += 1;
                }
                BlockState::Speculative => {
                    boundary_speculative = true;
                    break;
                }
                BlockState::Other => break,
            }
        }
        if blocks_advanced > 0 {
            let now_inst = io.now();
            if let Some(prev) = last_block_at {
                // Clamp individual block intervals and smooth asymmetrically
                // (damping upward spikes while halving toward a faster sample
                // on speedup) so a brief foreground pause cannot spike
                // `poll_sleep` past the ~0.9 ms 16 MiB lead drain window at
                // 18.5 GB/s.
                let sample = (now_inst.saturating_duration_since(prev) / blocks_advanced)
                    .min(POLL_SLEEP_MAX * 4);
                let smoothed = match avg_per_block {
                    None => sample,
                    Some(avg) if sample < avg => (avg + sample) / 2,
                    Some(avg) => (avg * 7 + sample) / 8,
                };
                avg_per_block = Some(smoothed);
                poll_sleep = (smoothed / 4).clamp(POLL_SLEEP_MIN, POLL_SLEEP_MAX);
            }
            last_block_at = Some(now_inst);
            last_progress = now_inst;
            settled_since = None;
        }
        if !despec_done && consumed.saturating_sub(aligned_start) >= DESPEC_AFTER {
            despec_initial_io(
                io,
                trigger_start,
                start.saturating_add(DESPEC_EXTRA).min(hint.size),
            );
            despec_done = true;
            last_block_at = Some(io.now());
        }
        if blocks_advanced == 0 {
            let now_inst = io.now();
            if now_inst.saturating_duration_since(last_progress) >= STALL_HARD {
                break;
            }
            if boundary_speculative {
                let since = *settled_since.get_or_insert(now_inst);
                if now_inst.saturating_duration_since(since) >= STALL_SETTLED {
                    break;
                }
            }
            io.sleep(poll_sleep);
        }
    }

    if !despec_done
        && (issued >= hint.size || consumed > aligned_start)
        && !io.cancelled()
        && io.normal_pressure()
        && io.enabled()
    {
        let end = start.saturating_add(DESPEC_EXTRA).min(hint.size);
        despec_initial_io(io, trigger_start, end);
    }
    Ok((calls, true))
}

fn drive_scan(
    file: &File,
    hint: &Advice,
    region: &Region,
    stopped: &AtomicBool,
    seq: u32,
    setting: &mut AdviceSetting,
) -> io::Result<(u64, bool)> {
    let Some(window) = Window::new(file, hint.size) else {
        return Ok((0, false));
    };
    let mut io = RealIo {
        file,
        window,
        region,
        stopped,
        seq,
        setting,
    };
    drive_scan_io(&mut io, hint).map_err(io::Error::from_raw_os_error)
}

/// The connections whose volumes workers are opening for the first time, one
/// entry for each worker.
static OPENING: Mutex<Vec<Vec<u8>>> = Mutex::new(Vec::new());

/// A worker's first open of its volume, noted from before the worker's thread
/// starts until the open returns. macOS holds that open while its Network
/// Volumes prompt waits for an answer, and an open in progress keeps the
/// volume from unmounting, though no process has a file open on it. The note
/// names the connection, as the volume's source does. It is no part of the
/// attachment, because the open can outlast the attachment, and no mount path,
/// because a forced unmount takes the volume out of the mount table while the
/// open still waits.
struct FirstOpen(Vec<u8>);
impl FirstOpen {
    fn note(source: &CStr) -> Self {
        let connection = connection(source).to_owned();
        OPENING
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(connection.clone());
        Self(connection)
    }

    /// Makes the open. The note goes when it returns, whatever it returns.
    fn during<T>(self, open: impl FnOnce() -> T) -> T {
        open()
    }
}
impl Drop for FirstOpen {
    fn drop(&mut self) {
        let mut opening = OPENING.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(index) = opening.iter().position(|entry| *entry == self.0) {
            opening.swap_remove(index);
        }
    }
}

/// The connection a volume's source names: the last component of its path,
/// without the query.
fn connection(source: &CStr) -> &[u8] {
    let path = source.to_bytes().split(|byte| *byte == b'?').next();
    path.and_then(|path| path.rsplit(|byte| *byte == b'/').next())
        .unwrap_or_default()
}

/// Whether a worker's first open of the volume of `connection`, a UUID's
/// text, is still in progress (Core/RotorFSCore.h).
///
/// # Safety
/// `connection` is null or a terminated string that stays live for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSAdviceIsOpening(connection: *const c_char) -> bool {
    if connection.is_null() {
        return false;
    }
    // SAFETY: the caller's string stays live through the call.
    let connection = unsafe { CStr::from_ptr(connection) }.to_bytes();
    OPENING
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .iter()
        .any(|entry| entry.eq_ignore_ascii_case(connection))
}

/// The worker never holds an attachment, a broker lock, an FSKit resource, or
/// any open descriptor while idle. Opening, advising and closing a descriptor
/// can all call the volume back. Detach cancels without ever waiting for those
/// calls.
fn run(
    mount: Mount,
    region: Weak<Region>,
    stopped: &AtomicBool,
    read_ahead: Option<AdviceEnabled>,
    first_open: FirstOpen,
) -> io::Result<()> {
    // SAFETY: plain pthread QoS hint for the current worker thread.
    unsafe {
        pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_USER_INITIATED as c_uint, 0);
    }
    if stopped.load(Ordering::Acquire) || region.strong_count() == 0 {
        return Ok(());
    }
    // Verify mount access once while holding only `Weak<Region>`, so a worker
    // blocked on macOS's Network Volumes prompt never pins a detached region
    // mapping. Drop the root descriptor immediately so an idle mount never
    // blocks Finder eject.
    let device = first_open.during(|| Ok::<_, io::Error>(mount.root()?.metadata()?.dev()))?;
    if stopped.load(Ordering::Acquire) {
        return Ok(());
    }
    let Some(region) = region.upgrade() else {
        return Ok(());
    };
    struct DisableOnExit<'a>(&'a Region);
    impl Drop for DisableOnExit<'_> {
        fn drop(&mut self) {
            self.0.advice_enable(false);
        }
    }
    let _disable = DisableOnExit(&region);
    let mut setting = AdviceSetting::new(read_ahead);
    let mut enabled = setting.is_enabled(now_secs());
    let mut seen = region.advice_sequence();
    region.advice_enable(enabled);
    oslog::LINK.write(libc::OS_LOG_TYPE_INFO, format_args!("kernel_advice ready"));

    let mut total_scans = 0u64;
    let mut total_calls = 0u64;
    let mut unbuffered: Option<(u64, u64, Instant)> = None;

    while !stopped.load(Ordering::Acquire) {
        let sequence = region
            .wait_advice(seen, Duration::from_secs(1))
            .map_err(io::Error::from_raw_os_error)?;
        if stopped.load(Ordering::Acquire) {
            break;
        }
        let was_enabled = enabled;
        if !sync_enabled(&region, &mut setting, &mut enabled, &mut seen, now_secs()) {
            seen = sequence;
            continue;
        }
        if !was_enabled {
            continue;
        }
        if sequence == seen {
            continue;
        }
        seen = sequence;
        let Some(hint) = region.advice_snapshot(seen) else {
            continue;
        };
        let at = now();
        if valid_hint(&hint, at).is_none() || !normal_pressure() {
            continue;
        }
        if let Some((file, size, when)) = unbuffered
            && file == hint.file
            && size == hint.size
            && when.elapsed() < UNBUFFERED_COOLDOWN
        {
            continue;
        }
        if cancelled(stopped, &region, seen) {
            continue;
        }
        let Some(file) = classify_open_result(mount.open(&hint, device))? else {
            continue;
        };
        let (calls, buffered) = drive_scan(&file, &hint, &region, stopped, seen, &mut setting)?;
        drop(file);
        // Reflect a live switch-off immediately on the shared region instead of
        // waiting for the next 1 s wakeup.
        sync_enabled(&region, &mut setting, &mut enabled, &mut seen, now_secs());
        if !buffered {
            unbuffered = Some((hint.file, hint.size, Instant::now()));
            continue;
        }
        unbuffered = None;
        if calls > 0 {
            total_scans += 1;
            total_calls += calls;
            if total_scans <= 4 || total_scans.is_multiple_of(32) {
                oslog::LINK.write(
                    libc::OS_LOG_TYPE_INFO,
                    format_args!(
                        "kernel_advice scans={total_scans} calls={total_calls} last_calls={calls}"
                    ),
                );
            }
        }
    }
    Ok(())
}

/// What the worker's thread does. The first open is noted here and not on the
/// thread, so a caller that saw the worker start finds the open in progress
/// until it returns. A worker that never runs takes its note with it.
fn worker(
    region: Weak<Region>,
    path: &CStr,
    source: &CStr,
    stopped: Arc<AtomicBool>,
    read_ahead: Option<AdviceEnabled>,
) -> impl FnOnce() + Send + 'static {
    let mount = Mount {
        path: path.to_owned(),
        source: source.to_owned(),
    };
    let first_open = FirstOpen::note(source);
    move || {
        if let Err(error) = run(mount, region, &stopped, read_ahead, first_open) {
            oslog::LINK.write(
                libc::OS_LOG_TYPE_INFO,
                format_args!(
                    "kernel_advice disabled errno={}",
                    error.raw_os_error().unwrap_or(0)
                ),
            );
        }
    }
}

pub(crate) fn start(
    region: Weak<Region>,
    path: &CStr,
    source: &CStr,
    stopped: Arc<AtomicBool>,
    read_ahead: Option<AdviceEnabled>,
) -> bool {
    std::thread::Builder::new()
        .name("RotorFS kernel read-ahead".into())
        .spawn(worker(region, path, source, stopped, read_ahead))
        .is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    /// A worker's first open is noted for its own connection from before the
    /// worker runs until the open returns, whatever it returns, and a worker
    /// that opens nothing leaves no note.
    #[test]
    fn first_open_is_noted_until_it_returns() {
        // Connections no other test names, since the notes are the process's.
        let source =
            c"rotorfs://connection/6D1B8E0A-52F4-4C0E-9A33-0F5E7C2B1A01?brokerPID=42&brokerSocket=/tmp/s";
        let own = c"6d1b8e0a-52f4-4c0e-9a33-0f5e7c2b1a01";
        let other = c"6D1B8E0A-52F4-4C0E-9A33-0F5E7C2B1A02";
        // SAFETY: the string outlives the call.
        let opening = |connection: &CStr| unsafe { RotorFSAdviceIsOpening(connection.as_ptr()) };
        // SAFETY: null is answered without a read.
        assert!(!unsafe { RotorFSAdviceIsOpening(ptr::null()) });
        assert!(!opening(own));

        // The note is there while the open is made and gone once it returns.
        for result in [Ok(7), Err(libc::EPERM)] {
            let returned = FirstOpen::note(source).during(|| {
                assert!(opening(own) && !opening(other) && !opening(c""));
                result
            });
            assert_eq!(returned, result);
            assert!(!opening(own));
        }

        // Two workers on one volume, as after a reconnect whose earlier open
        // still waits: the volume is being opened until both return.
        let first = FirstOpen::note(source);
        FirstOpen::note(source).during(|| ());
        assert!(opening(own));
        drop(first);
        assert!(!opening(own));

        // A worker notes its open before it runs. One that never runs, as when
        // its thread cannot start, one told to stop before it opens anything,
        // and one that finds no RotorFS volume at its path all end the note.
        let name = CString::new(format!("/rfs-open-{}", std::process::id())).unwrap();
        let _ = crate::region::unlink(&name);
        let region = Arc::new(Region::create(&name, 8, 256).unwrap());
        let _ = crate::region::unlink(&name);
        let make = |stopped| {
            worker(
                Arc::downgrade(&region),
                c"/Volumes/rotorfs-first-open-test",
                source,
                Arc::new(AtomicBool::new(stopped)),
                None,
            )
        };
        let never = make(false);
        assert!(opening(own));
        drop(never);
        assert!(!opening(own));
        for stopped in [true, false] {
            let run = make(stopped);
            assert!(opening(own));
            run();
            assert!(!opening(own));
        }
    }

    /// A scan on a clock of its own: each callback finishes 1 ms after the
    /// one before, well inside TRACK_IDLE, and only `idle` adds a longer gap.
    struct Timed {
        scan: Scan,
        now: Instant,
    }
    impl Timed {
        fn new() -> Self {
            Self {
                scan: Scan::default(),
                now: Instant::now(),
            }
        }
        fn observe(&mut self, owner: (u64, u64), offset: u64, size: u64, serial: bool) -> Action {
            self.now += Duration::from_millis(1);
            self.scan.observe(owner, offset, size, serial, self.now)
        }
        /// Lets `gap` pass on top of the next callback's 1 ms.
        fn idle(&mut self, gap: Duration) {
            self.now += gap;
        }
    }
    impl std::ops::Deref for Timed {
        type Target = Scan;
        fn deref(&self) -> &Scan {
            &self.scan
        }
    }
    impl std::ops::DerefMut for Timed {
        fn deref_mut(&mut self) -> &mut Scan {
            &mut self.scan
        }
    }

    fn trigger_scan(size: u64) -> Timed {
        let mut s = Timed::new();
        assert!(!s.engaged());
        for i in 0..64 {
            assert_eq!(
                s.observe((2, 7), i * MIB, size, true),
                if i == 63 { Action::Issue } else { Action::None }
            );
            assert!(s.engaged());
        }
        s
    }

    #[test]
    fn active_scan_accepts_concurrent_out_of_order_stream_without_withdrawing() {
        let mut s = trigger_scan(512 * MIB);
        for base in (64..256).step_by(8) {
            // Concurrent F_RDADVISE callbacks arrive out of order with serial=false.
            for delta in [3, 1, 7, 0, 5, 2, 6, 4] {
                assert_eq!(
                    s.observe((2, 7), (base + delta) * MIB, 512 * MIB, false),
                    Action::None
                );
            }
        }
        assert!(s.active);
        assert_eq!(s.frontier, 256 * MIB);
    }

    #[test]
    fn serial_fallback_during_active_scan_reissues_after_full_run() {
        let mut s = trigger_scan(512 * MIB);
        // If the Agent exited transiently and reads fall back to serial, 64
        // consecutive serial clusters re-issue a fresh hint.
        for i in 64..128 {
            assert_eq!(
                s.observe((2, 7), i * MIB, 512 * MIB, true),
                if i == 127 {
                    Action::Issue
                } else {
                    Action::None
                }
            );
        }
        // Any non-serial callback resets the serial fallback streak.
        for i in 128..160 {
            assert_eq!(s.observe((2, 7), i * MIB, 512 * MIB, true), Action::None);
        }
        assert_eq!(s.observe((2, 7), 160 * MIB, 512 * MIB, false), Action::None);
        for i in 161..224 {
            assert_eq!(s.observe((2, 7), i * MIB, 512 * MIB, true), Action::None);
        }
        assert_eq!(s.observe((2, 7), 224 * MIB, 512 * MIB, true), Action::Issue);
    }

    #[test]
    fn seek_to_second_extent_withdraws_and_retriggers_cleanly() {
        let size = 1024 * MIB;
        let mut s = trigger_scan(size);
        // Jump far ahead (e.g. second extent of a large mapped file).
        assert_eq!(s.observe((2, 7), 512 * MIB, size, true), Action::Withdraw);
        assert!(!s.active);
        // Next 63 contiguous clusters re-trigger for the new extent.
        for i in 513..576 {
            assert_eq!(
                s.observe((2, 7), i * MIB, size, true),
                if i == 575 {
                    Action::Issue
                } else {
                    Action::None
                }
            );
        }
        assert!(s.active);
        assert_eq!(s.frontier, 576 * MIB);
    }

    #[test]
    fn page_aligned_non_mib_offset_scan_triggers_and_stays_active() {
        // Matches an unaligned page-aligned POSIX_MADV_WILLNEED extent (e.g.
        // +704 KiB mod 1 MiB) followed by 1 MiB-aligned concurrent F_RDADVISE.
        let unaligned = 704 * 1024;
        let base = 512 * MIB + unaligned;
        let size = 1024 * MIB;
        let mut s = trigger_scan(size);
        assert_eq!(s.observe((2, 7), base, size, true), Action::Withdraw);
        assert!(!s.active);
        for i in 1..64 {
            assert_eq!(
                s.observe((2, 7), base + i * MIB, size, true),
                if i == 63 { Action::Issue } else { Action::None }
            );
        }
        assert!(s.active);
        let hint_offset = base + 64 * MIB;
        assert_eq!(s.frontier, hint_offset);
        let h = Advice {
            file: 7,
            offset: hint_offset,
            size,
            issued_ns: 10,
            path: "a".into(),
        };
        assert_eq!(valid_hint(&h, 10), Some(size - hint_offset));
        // Subsequent 1 MiB-aligned concurrent F_RDADVISE callbacks stay active.
        let aligned = hint_offset.next_multiple_of(MIB);
        for delta in [3, 1, 0, 2, 7, 5, 4, 6] {
            assert_eq!(
                s.observe((2, 7), aligned + delta * MIB, size, false),
                Action::None
            );
        }
        assert!(s.active);
        // Sub-page offsets still reject and withdraw.
        assert_eq!(
            s.observe((2, 7), aligned + 512, size, true),
            Action::Withdraw
        );
        assert!(!s.engaged());
    }

    #[test]
    fn idle_expiry_competing_file_handle_change_and_sparse_reads_stop() {
        // Competing file, handle change, backward seek, and far forward jump all withdraw.
        for (owner, offset) in [((3, 7), 64), ((2, 8), 64), ((2, 7), 0), ((2, 7), 200)] {
            let mut s = trigger_scan(512 * MIB);
            assert_eq!(
                s.observe(owner, offset * MIB, 512 * MIB, true),
                Action::Withdraw
            );
            assert!(!s.active);
        }
        // Idle expiry during active scan withdraws and starts tracking fresh.
        let mut s = trigger_scan(512 * MIB);
        s.idle(2 * ACTIVE_IDLE);
        assert_eq!(
            s.observe((2, 7), 64 * MIB, 512 * MIB, true),
            Action::Withdraw
        );
        assert!(!s.active);
        // During the ramp-up a gap of exactly TRACK_IDLE before the 33rd
        // cluster keeps the count, so the hint comes on the 64th. A longer gap
        // starts the count over there, so the hint waits for 64 more clusters.
        let ms = Duration::from_millis(1);
        for (gap, issue_at) in [(TRACK_IDLE, 63), (TRACK_IDLE + ms, 95)] {
            let mut s = Timed::new();
            for i in 0..=issue_at {
                if i == 32 {
                    s.idle(gap - ms);
                }
                assert_eq!(
                    s.observe((2, 7), i * MIB, 512 * MIB, true),
                    if i == issue_at {
                        Action::Issue
                    } else {
                        Action::None
                    },
                    "a {gap:?} gap, cluster {i}"
                );
            }
        }
        // Reset scopes to the matching file ID only.
        let mut s = trigger_scan(512 * MIB);
        assert_eq!(s.reset(Some(3)), Action::None);
        assert!(s.engaged());
        assert_eq!(s.reset(Some(2)), Action::Withdraw);
        assert!(!s.engaged());
        assert_eq!(s.reset(None), Action::None);
        // Concurrent or strided reads never trigger a fresh scan.
        let mut s = Timed::new();
        for i in 0..256 {
            assert_eq!(s.observe((2, 7), i * MIB, 512 * MIB, false), Action::None);
            assert_eq!(
                s.observe((2, 7), i * 2 * MIB, 512 * MIB, true),
                Action::None
            );
        }
    }

    #[test]
    fn hint_validation_and_mount_matching() {
        let mut h = Advice {
            file: 7,
            offset: START,
            size: START + 2 * MIB + 5,
            issued_ns: 10,
            path: "a".into(),
        };
        assert_eq!(valid_hint(&h, 10), Some(2 * MIB + 5));
        assert_eq!(valid_hint(&h, 9), None);
        assert_eq!(valid_hint(&h, 11 + MAX_AGE_NS), None);
        h.size = u64::MAX;
        assert_eq!(valid_hint(&h, 10), None);
        h.size = 512 * MIB;
        assert_eq!(valid_hint(&h, 10), Some(512 * MIB - START));
        h.offset += 1;
        assert_eq!(valid_hint(&h, 10), None);
        h.offset = 512 * MIB;
        assert_eq!(valid_hint(&h, 10), None);
        assert!(matches(&[97, 98, 0], b"ab"));
        assert!(!matches(&[97, 98, 99], b"ab"));
    }

    fn copy_cstr(dst: &mut [c_char], src: &[u8]) {
        dst.fill(0);
        for (slot, &byte) in dst.iter_mut().zip(src.iter()) {
            *slot = byte as c_char;
        }
    }

    fn fake_statfs(flags: u32, fstype: &[u8], from: &[u8], on: &[u8]) -> libc::statfs {
        // SAFETY: zero-initialized statfs is valid for test field population.
        let mut fs: libc::statfs = unsafe { std::mem::zeroed() };
        fs.f_flags = flags;
        copy_cstr(&mut fs.f_fstypename, fstype);
        copy_cstr(&mut fs.f_mntfromname, from);
        copy_cstr(&mut fs.f_mntonname, on);
        fs
    }

    #[test]
    fn mount_verify_accepts_ro_and_rw_rotorfs_mounts_only() {
        let mount = Mount {
            path: CString::new("/Volumes/Models").unwrap(),
            source: CString::new("rotorfs://session-1").unwrap(),
        };
        let ro = fake_statfs(
            libc::MNT_RDONLY as u32,
            b"rotorfs",
            b"rotorfs://session-1",
            b"/Volumes/Models",
        );
        assert!(mount.verify_statfs(&ro).is_ok());

        let rw = fake_statfs(0, b"rotorfs", b"rotorfs://session-1", b"/Volumes/Models");
        assert!(mount.verify_statfs(&rw).is_ok());

        for bad in [
            fake_statfs(0, b"apfs", b"rotorfs://session-1", b"/Volumes/Models"),
            fake_statfs(0, b"rotorfs", b"rotorfs://session-2", b"/Volumes/Models"),
            fake_statfs(0, b"rotorfs", b"rotorfs://session-1", b"/Volumes/Other"),
        ] {
            assert_eq!(
                mount.verify_statfs(&bad).unwrap_err().raw_os_error(),
                Some(libc::ESTALE)
            );
        }
    }

    type SleepHook = Box<dyn FnMut(&mut FakeIo)>;

    struct FakeIo {
        page: u64,
        clock: Instant,
        pages: HashMap<u64, c_int>,
        advised: Vec<(u64, u64)>,
        touched: Vec<u64>,
        sleeps: Vec<Duration>,
        queries: Vec<u64>,
        cancelled: bool,
        enabled: bool,
        pressure_ok: bool,
        advise_error: Option<c_int>,
        advise_fail_after: Option<(usize, c_int)>,
        touch_cost: Duration,
        on_sleep: Option<SleepHook>,
    }

    impl FakeIo {
        fn new() -> Self {
            Self {
                page: 16384,
                clock: Instant::now(),
                pages: HashMap::new(),
                advised: Vec::new(),
                touched: Vec::new(),
                sleeps: Vec::new(),
                queries: Vec::new(),
                cancelled: false,
                enabled: true,
                pressure_ok: true,
                advise_error: None,
                advise_fail_after: None,
                touch_cost: Duration::ZERO,
                on_sleep: None,
            }
        }

        fn mark_cluster_consumed(&mut self, cluster: u64) {
            self.pages.insert(cluster + MIB / 2, PAGE_CONSUMED);
            self.pages.insert(cluster + MIB - self.page, PAGE_CONSUMED);
        }

        fn mark_block(&mut self, offset: u64, step: u64, disp: c_int) {
            let mut sub = 0;
            while sub < step {
                self.pages.insert(offset + sub + MIB / 2, disp);
                sub += MIB;
            }
            self.pages.insert(offset + step - self.page, disp);
        }
    }

    impl ScanIo for FakeIo {
        fn page_size(&self) -> u64 {
            self.page
        }

        fn query_page(&mut self, offset: u64) -> Option<c_int> {
            self.queries.push(offset);
            Some(self.pages.get(&offset).copied().unwrap_or(0))
        }

        fn advise(&mut self, offset: u64, length: u64) -> Result<(), c_int> {
            if let Some(code) = self.advise_error {
                return Err(code);
            }
            if let Some((limit, code)) = self.advise_fail_after
                && self.advised.len() >= limit
            {
                return Err(code);
            }
            self.advised.push((offset, length));
            // XNU marks advised pages PRESENT | SPECULATIVE.
            if length == CHUNK {
                self.mark_block(offset, length, PAGE_SPECULATIVE_SETTLED);
            } else {
                let last_page = (offset + length - 1) & !(self.page - 1);
                self.pages.insert(last_page, PAGE_SPECULATIVE_SETTLED);
            }
            Ok(())
        }

        fn touch_page(&mut self, offset: u64) {
            self.clock += self.touch_cost;
            self.touched.push(offset);
            self.pages.insert(offset, PAGE_CONSUMED);
        }

        fn cancelled(&self) -> bool {
            self.cancelled
        }

        fn enabled(&mut self) -> bool {
            self.enabled
        }

        fn normal_pressure(&self) -> bool {
            self.pressure_ok
        }

        fn now(&self) -> Instant {
            self.clock
        }

        fn sleep(&mut self, duration: Duration) {
            self.sleeps.push(duration);
            self.clock += duration;
            if let Some(mut hook) = self.on_sleep.take() {
                hook(self);
                self.on_sleep = Some(hook);
            }
        }
    }

    fn test_hint(offset: u64, size: u64) -> Advice {
        Advice {
            file: 7,
            size,
            offset,
            issued_ns: 1,
            path: "model.gguf".into(),
        }
    }

    #[test]
    fn drive_scan_caps_lead_at_16_mib_and_handles_non_mib_eof() {
        let size = START + 21 * MIB + 12345;
        let hint = test_hint(START, size);
        let mut io = FakeIo::new();
        io.mark_cluster_consumed(START - 2 * MIB);
        // Seed speculative cluster heads in the initial 64 MiB trigger window,
        // plus one dirty page that despec must never touch.
        for i in 0..64 {
            let state = if i == 5 {
                VM_PAGE_QUERY_PAGE_PRESENT
                    | VM_PAGE_QUERY_PAGE_SPECULATIVE
                    | VM_PAGE_QUERY_PAGE_DIRTY
            } else {
                PAGE_SPECULATIVE_SETTLED
            };
            io.pages.insert(i * MIB, state);
        }
        // Each sleep simulates the foreground consuming one 4 MiB block after 1 ms.
        let mut next_consume = START;
        io.on_sleep = Some(Box::new(move |io: &mut FakeIo| {
            // At every point before consuming next_consume, issued may be at most
            // LEAD (16 MiB) ahead of next_consume.
            let max_issued = io
                .advised
                .iter()
                .map(|&(off, len)| off + len)
                .max()
                .unwrap_or(START);
            assert!(
                max_issued <= next_consume + LEAD,
                "issued {max_issued} exceeded consumed {next_consume} + LEAD"
            );
            io.clock += Duration::from_millis(1);
            io.mark_block(next_consume, STEP, PAGE_CONSUMED);
            next_consume += STEP;
        }));
        let (calls, buffered) = drive_scan_io(&mut io, &hint).unwrap();
        assert!(buffered);
        // 21 MiB + 12345 = five 4 MiB chunks + one 1 MiB + 12345 tail chunk.
        assert_eq!(calls, 6);
        assert_eq!(
            io.advised,
            vec![
                (START, 4 * MIB),
                (START + 4 * MIB, 4 * MIB),
                (START + 8 * MIB, 4 * MIB),
                (START + 12 * MIB, 4 * MIB),
                (START + 16 * MIB, 4 * MIB),
                (START + 20 * MIB, MIB + 12345),
            ]
        );
        // Despec promoted all 63 clean speculative heads and skipped the dirty one.
        assert_eq!(io.touched.len(), 63);
        assert!(!io.touched.contains(&(5 * MIB)));
    }

    #[test]
    fn drive_scan_exits_on_settled_stall_hard_stall_cancel_pressure_and_nocache() {
        let hint = test_hint(START, START + 256 * MIB);

        // 1. F_NOCACHE (probe cluster not present) returns buffered=false with zero calls.
        let mut nocache = FakeIo::new();
        assert_eq!(drive_scan_io(&mut nocache, &hint), Ok((0, false)));
        assert!(nocache.advised.is_empty());

        // 2. Settled stall: advised pages stay SPECULATIVE, exits at STALL_SETTLED (40 ms).
        let mut settled = FakeIo::new();
        settled.mark_cluster_consumed(START - 2 * MIB);
        let t0 = settled.clock;
        assert_eq!(drive_scan_io(&mut settled, &hint), Ok((4, true)));
        let elapsed = settled.clock.saturating_duration_since(t0);
        assert!(elapsed >= STALL_SETTLED && elapsed < STALL_SETTLED + POLL_SLEEP_MAX);
        // Verify no duplicate consecutive queries to the exact same boundary page in one round.
        let tail = START + STEP - settled.page;
        let tail_queries = settled.queries.iter().filter(|&&o| o == tail).count();
        // 1 pre-advise probe + 1 probe per poll round (not 2 per poll round).
        assert_eq!(tail_queries, settled.sleeps.len() + 2);

        // 3. Hard stall: pages never settle even as speculative, exits at STALL_HARD (500 ms).
        let mut hard = FakeIo::new();
        hard.mark_cluster_consumed(START - 2 * MIB);
        let mut first = true;
        hard.on_sleep = Some(Box::new(move |io: &mut FakeIo| {
            if first {
                first = false;
                io.pages.remove(&(START + STEP - io.page));
            }
        }));
        let t0 = hard.clock;
        assert_eq!(drive_scan_io(&mut hard, &hint), Ok((4, true)));
        let elapsed = hard.clock.saturating_duration_since(t0);
        assert!(elapsed >= STALL_HARD && elapsed < STALL_HARD + POLL_SLEEP_MAX);

        // 4. Adaptive poll sleep scales up on a slow reader (~4 ms per 4 MiB = 1 GB/s).
        let mut slow = FakeIo::new();
        slow.mark_cluster_consumed(START - 2 * MIB);
        let mut step = 0u64;
        slow.on_sleep = Some(Box::new(move |io: &mut FakeIo| {
            if step < 3 {
                io.clock += Duration::from_millis(4);
                io.mark_block(START + step * STEP, STEP, PAGE_CONSUMED);
                step += 1;
            } else {
                io.cancelled = true;
            }
        }));
        assert_eq!(drive_scan_io(&mut slow, &hint), Ok((7, true)));
        assert!(
            slow.sleeps.last().copied().unwrap() >= Duration::from_micros(900),
            "adaptive sleep should scale toward per_block/4: {:?}",
            slow.sleeps
        );

        // 5. Memory pressure aborts immediately.
        let mut pressure = FakeIo::new();
        pressure.mark_cluster_consumed(START - 2 * MIB);
        pressure.pressure_ok = false;
        assert_eq!(drive_scan_io(&mut pressure, &hint), Ok((0, true)));

        // 6. Permanent advise error propagates Err(EPERM).
        let mut denied = FakeIo::new();
        denied.mark_cluster_consumed(START - 2 * MIB);
        denied.advise_error = Some(libc::EPERM);
        assert_eq!(drive_scan_io(&mut denied, &hint), Err(libc::EPERM));
    }

    #[test]
    fn drive_scan_does_not_runaway_on_sparsely_preresident_file() {
        let hint = test_hint(START, START + 512 * MIB);
        let mut io = FakeIo::new();
        io.mark_cluster_consumed(START - 2 * MIB);
        // Mark only the first MAX_PRE_RESIDENT_SKIP (64 MiB = 16 blocks)
        // pre-resident and leave blocks 16..128 cold. Removing the cap would
        // walk past 64 MiB and advise block 16.
        for block in 0..(MAX_PRE_RESIDENT_SKIP / CHUNK) {
            io.mark_block(START + block * CHUNK, CHUNK, PAGE_CONSUMED);
        }
        assert_eq!(drive_scan_io(&mut io, &hint), Ok((0, true)));
        assert!(io.advised.is_empty());
        let max_query = io.queries.iter().copied().max().unwrap();
        assert!(
            max_query < START + MAX_PRE_RESIDENT_SKIP,
            "queries exceeded MAX_PRE_RESIDENT_SKIP: max={max_query}"
        );
    }

    #[test]
    fn drive_scan_resumes_advising_after_short_preresident_hole() {
        let hint = test_hint(START, START + 256 * MIB);
        let mut io = FakeIo::new();
        io.mark_cluster_consumed(START - 2 * MIB);
        // 24 MiB (< 64 MiB MAX_PRE_RESIDENT_SKIP) pre-resident hole followed by
        // cold blocks: skips the 6 pre-resident chunks and advises block 6.
        let hole_blocks = 6u64;
        for block in 0..hole_blocks {
            io.mark_block(START + block * CHUNK, CHUNK, PAGE_CONSUMED);
        }
        io.on_sleep = Some(Box::new(|io: &mut FakeIo| {
            io.cancelled = true;
        }));
        let (calls, buffered) = drive_scan_io(&mut io, &hint).unwrap();
        assert!(buffered);
        assert!(calls >= 1);
        assert_eq!(
            io.advised.first().copied(),
            Some((START + hole_blocks * CHUNK, CHUNK))
        );
        assert!(
            io.advised
                .iter()
                .all(|&(off, _)| off >= START + hole_blocks * CHUNK)
        );
    }

    #[test]
    fn drive_scan_despecs_initial_trigger_on_early_stall_after_progress() {
        let hint = test_hint(START, START + 256 * MIB);

        // 1. Early settled stall after consuming 8 MiB (< 64 MiB DESPEC_AFTER).
        let mut stall = FakeIo::new();
        stall.mark_cluster_consumed(START - 2 * MIB);
        for i in 0..64 {
            stall.pages.insert(i * MIB, PAGE_SPECULATIVE_SETTLED);
        }
        let mut consumed_blocks = 0u64;
        stall.on_sleep = Some(Box::new(move |io: &mut FakeIo| {
            if consumed_blocks < 2 {
                io.mark_block(START + consumed_blocks * STEP, STEP, PAGE_CONSUMED);
                consumed_blocks += 1;
            }
        }));
        let (calls, buffered) = drive_scan_io(&mut stall, &hint).unwrap();
        assert!(buffered);
        assert_eq!(calls, 6);
        assert_eq!(stall.touched.len(), 64);

        // 2. Pre-resident skip cap exit after advancing 48 MiB (< 64 MiB DESPEC_AFTER).
        let mut preresident = FakeIo::new();
        preresident.mark_cluster_consumed(START - 2 * MIB);
        for i in 0..64 {
            preresident.pages.insert(i * MIB, PAGE_SPECULATIVE_SETTLED);
        }
        for block in 0..(MAX_PRE_RESIDENT_SKIP / CHUNK) {
            preresident.mark_block(START + block * CHUNK, CHUNK, PAGE_CONSUMED);
        }
        assert_eq!(drive_scan_io(&mut preresident, &hint), Ok((0, true)));
        assert_eq!(preresident.touched.len(), 64);

        // 3. Transient advise error after consuming 12 MiB (< 64 MiB DESPEC_AFTER).
        let mut transient = FakeIo::new();
        transient.mark_cluster_consumed(START - 2 * MIB);
        for i in 0..64 {
            transient.pages.insert(i * MIB, PAGE_SPECULATIVE_SETTLED);
        }
        transient.advise_fail_after = Some((6, libc::EIO));
        let mut transient_blocks = 0u64;
        transient.on_sleep = Some(Box::new(move |io: &mut FakeIo| {
            if transient_blocks < 3 {
                io.mark_block(START + transient_blocks * STEP, STEP, PAGE_CONSUMED);
                transient_blocks += 1;
            }
        }));
        let (calls, buffered) = drive_scan_io(&mut transient, &hint).unwrap();
        assert!(buffered);
        assert_eq!(calls, 6);
        assert_eq!(transient.touched.len(), 64);
    }

    #[test]
    fn drive_scan_poll_sleep_resists_pause_spike_and_despec_cost() {
        let hint = test_hint(START, START + 256 * MIB);

        // Fast 18.5 GB/s reader (~225 us per 4 MiB) experiences a 20 ms pause
        // (< STALL_SETTLED) then resumes: smoothed poll_sleep must stay well
        // below the ~900 us drain time of LEAD (16 MiB) and recover quickly.
        let mut io = FakeIo::new();
        io.mark_cluster_consumed(START - 2 * MIB);
        let mut block = 0u64;
        io.on_sleep = Some(Box::new(move |io: &mut FakeIo| {
            if block < 8 {
                let delta = if block == 4 {
                    Duration::from_millis(20)
                } else {
                    Duration::from_micros(225)
                };
                io.clock += delta;
                io.mark_block(START + block * STEP, STEP, PAGE_CONSUMED);
                block += 1;
            } else {
                io.cancelled = true;
            }
        }));
        assert_eq!(drive_scan_io(&mut io, &hint), Ok((12, true)));
        // `io.sleeps[5]` is scheduled immediately after block 4's 20 ms pause.
        let spike = io.sleeps[5];
        assert!(
            spike < Duration::from_micros(500),
            "post-pause poll_sleep should stay below 16 MiB drain time: {spike:?}, sleeps={:?}",
            io.sleeps
        );
        let final_sleep = io.sleeps.last().copied().unwrap();
        assert!(
            final_sleep < spike,
            "poll_sleep should halve toward faster samples as fast blocks resume: spike={spike:?}, final={final_sleep:?}"
        );

        // Time spent in despec_initial_io at DESPEC_AFTER (64 MiB) must not be
        // billed to the next block interval.
        let mut despec = FakeIo::new();
        despec.mark_cluster_consumed(START - 2 * MIB);
        for i in 0..64 {
            despec.pages.insert(i * MIB, PAGE_SPECULATIVE_SETTLED);
        }
        // 64 touches * 250 us = 16 ms spent inside despec_initial_io.
        despec.touch_cost = Duration::from_micros(250);
        let mut step = 0u64;
        despec.on_sleep = Some(Box::new(move |io: &mut FakeIo| {
            if step < 20 {
                io.clock += Duration::from_micros(225);
                io.mark_block(START + step * STEP, STEP, PAGE_CONSUMED);
                step += 1;
            } else {
                io.cancelled = true;
            }
        }));
        let (_, buffered) = drive_scan_io(&mut despec, &hint).unwrap();
        assert!(buffered);
        assert_eq!(despec.touched.len(), 64);
        assert!(
            despec
                .sleeps
                .iter()
                .all(|&s| s < Duration::from_micros(150)),
            "despec cost should not inflate poll_sleep: {:?}",
            despec.sleeps
        );
    }

    #[test]
    fn live_preference_stops_active_scan_and_syncs_region_enable_at_1hz() {
        // 1. Turning read-ahead off mid-scan stops advising immediately and
        // skips despec_initial_io.
        let hint = test_hint(START, START + 256 * MIB);
        let mut io = FakeIo::new();
        io.mark_cluster_consumed(START - 2 * MIB);
        for i in 0..64 {
            io.pages.insert(i * MIB, PAGE_SPECULATIVE_SETTLED);
        }
        let mut step = 0u64;
        io.on_sleep = Some(Box::new(move |io: &mut FakeIo| {
            if step < 2 {
                io.mark_block(START + step * STEP, STEP, PAGE_CONSUMED);
                step += 1;
            } else {
                io.enabled = false;
            }
        }));
        assert_eq!(drive_scan_io(&mut io, &hint), Ok((6, true)));
        assert!(io.touched.is_empty());

        // 2. AdviceSetting wraps crate::setting::Setting (1 Hz poll) and
        // sync_enabled clears and restores region.advice_enable on live flips.
        static LIVE_PREF: AtomicBool = AtomicBool::new(true);
        static LIVE_READS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        unsafe extern "C" fn read_pref() -> bool {
            LIVE_READS.fetch_add(1, Ordering::Relaxed);
            LIVE_PREF.load(Ordering::Acquire)
        }
        LIVE_PREF.store(true, Ordering::Release);
        LIVE_READS.store(0, Ordering::Relaxed);

        let name = CString::new(format!("/rf-ka-pref-{}", std::process::id())).unwrap();
        let _ = crate::region::unlink(&name);
        let region = Region::create(&name, 8, 256).unwrap();
        let _ = crate::region::unlink(&name);

        let mut setting = AdviceSetting::new(Some(read_pref));
        let mut enabled = setting.is_enabled(100.0);
        let mut seen = region.advice_sequence();
        assert!(enabled);
        assert_eq!(LIVE_READS.load(Ordering::Relaxed), 1);
        region.advice_enable(enabled);
        assert!(region.advice_enabled());

        // Flip off within the 1 s cache window: cached true persists.
        LIVE_PREF.store(false, Ordering::Release);
        assert!(sync_enabled(
            &region,
            &mut setting,
            &mut enabled,
            &mut seen,
            100.5
        ));
        assert_eq!(LIVE_READS.load(Ordering::Relaxed), 1);
        assert!(region.advice_enabled());

        // At >= 1 s: re-reads false and clears region.advice_enable(false).
        assert!(!sync_enabled(
            &region,
            &mut setting,
            &mut enabled,
            &mut seen,
            101.0
        ));
        assert_eq!(LIVE_READS.load(Ordering::Relaxed), 2);
        assert!(!enabled);
        assert!(!region.advice_enabled());

        // Sequence advances while disabled; turning back on at >= 2 s restores
        // advice_enable(true) and advances `seen` past stale hints.
        region.publish_advice(Some(&hint));
        let seq_while_off = region.advice_sequence();
        assert_ne!(seq_while_off, seen);
        LIVE_PREF.store(true, Ordering::Release);
        assert!(sync_enabled(
            &region,
            &mut setting,
            &mut enabled,
            &mut seen,
            102.0
        ));
        assert_eq!(LIVE_READS.load(Ordering::Relaxed), 3);
        assert!(enabled);
        assert!(region.advice_enabled());
        assert_eq!(seen, seq_while_off);

        // None callback always stays enabled.
        let mut always = AdviceSetting::new(None);
        assert!(always.is_enabled(0.0));
        assert!(always.is_enabled(10.0));
    }

    #[test]
    fn open_in_root_and_verify_file_meta_reject_mismatches_symlinks_and_escapes() {
        struct TempDir(std::path::PathBuf);
        impl Drop for TempDir {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }

        let base = std::env::temp_dir().join(format!(
            "rotorfs-ka-open-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let _ = std::fs::remove_dir_all(&base);
        std::fs::create_dir_all(base.join("root/sub")).unwrap();
        let _cleanup = TempDir(base.clone());

        let root_path = std::fs::canonicalize(base.join("root")).unwrap();
        let file_path = root_path.join("sub/model.gguf");
        std::fs::write(&file_path, [0x42u8; 4096]).unwrap();
        let outside_path = base.join("outside.gguf");
        std::fs::write(&outside_path, [0x11u8; 4096]).unwrap();
        std::os::unix::fs::symlink("sub/model.gguf", root_path.join("link.gguf")).unwrap();
        std::os::unix::fs::symlink("sub", root_path.join("sublink")).unwrap();

        let root = OpenOptions::new()
            .read(true)
            .custom_flags(FLAGS | libc::O_DIRECTORY)
            .open(&root_path)
            .unwrap();
        let device = root.metadata().unwrap().dev();
        let file_meta = std::fs::metadata(&file_path).unwrap();
        let good = Advice {
            file: file_meta.ino(),
            size: file_meta.len(),
            offset: START,
            issued_ns: 1,
            path: "sub/model.gguf".into(),
        };

        // Valid relative regular file with matching dev/ino/size opens cleanly.
        assert!(open_in_root(&root, &good, device).is_ok());

        // Direct verify_file_meta checks: dev, ino, size, and non-regular file.
        assert_eq!(
            verify_file_meta(&file_meta, &good, device.wrapping_add(1))
                .unwrap_err()
                .raw_os_error(),
            Some(libc::ESTALE)
        );
        let mut bad_ino = good.clone();
        bad_ino.file = file_meta.ino().wrapping_add(1);
        assert_eq!(
            open_in_root(&root, &bad_ino, device)
                .unwrap_err()
                .raw_os_error(),
            Some(libc::ESTALE)
        );
        let mut bad_size = good.clone();
        bad_size.size = file_meta.len() + 1;
        assert_eq!(
            open_in_root(&root, &bad_size, device)
                .unwrap_err()
                .raw_os_error(),
            Some(libc::ESTALE)
        );
        assert_eq!(
            open_in_root(&root, &good, device.wrapping_add(1))
                .unwrap_err()
                .raw_os_error(),
            Some(libc::ESTALE)
        );
        let dir_meta = std::fs::metadata(root_path.join("sub")).unwrap();
        let dir_hint = Advice {
            file: dir_meta.ino(),
            size: dir_meta.len(),
            offset: START,
            issued_ns: 1,
            path: "sub".into(),
        };
        assert_eq!(
            open_in_root(&root, &dir_hint, device)
                .unwrap_err()
                .raw_os_error(),
            Some(libc::ESTALE)
        );

        // Symlinks (leaf and intermediate) are rejected by O_NOFOLLOW_ANY.
        for link in ["link.gguf", "sublink/model.gguf"] {
            let mut h = good.clone();
            h.path = link.into();
            assert_eq!(
                open_in_root(&root, &h, device).unwrap_err().raw_os_error(),
                Some(libc::ELOOP),
                "symlink path {link} must fail with ELOOP"
            );
        }

        // Parent traversal and absolute paths are rejected with EINVAL.
        for escape in ["../outside.gguf", "sub/../../outside.gguf", "/etc/hosts"] {
            let mut h = good.clone();
            h.path = escape.into();
            assert_eq!(
                open_in_root(&root, &h, device).unwrap_err().raw_os_error(),
                Some(libc::EINVAL),
                "escape path {escape} must fail with EINVAL"
            );
        }
    }

    #[test]
    fn errno_classification_distinguishes_permanent_and_transient_errors() {
        for permanent in [libc::EPERM, libc::EACCES, libc::ENOTSUP] {
            assert!(is_permanent_errno(permanent));
            let err = io::Error::from_raw_os_error(permanent);
            assert_eq!(
                classify_open_result::<()>(Err(err))
                    .unwrap_err()
                    .raw_os_error(),
                Some(permanent)
            );
            let mut io = FakeIo::new();
            io.mark_cluster_consumed(START - 2 * MIB);
            io.advise_error = Some(permanent);
            assert_eq!(
                drive_scan_io(&mut io, &test_hint(START, START + 256 * MIB)),
                Err(permanent)
            );
        }
        assert_eq!(classify_open_result(Ok(42)).unwrap(), Some(42));
        for transient in [
            libc::ENOENT,
            libc::ESTALE,
            libc::EIO,
            libc::EINTR,
            libc::ENOMEM,
            libc::ELOOP,
            libc::EINVAL,
        ] {
            assert!(!is_permanent_errno(transient));
            let err = io::Error::from_raw_os_error(transient);
            assert_eq!(classify_open_result::<()>(Err(err)).unwrap(), None);
            let mut io = FakeIo::new();
            io.mark_cluster_consumed(START - 2 * MIB);
            io.advise_error = Some(transient);
            assert_eq!(
                drive_scan_io(&mut io, &test_hint(START, START + 256 * MIB)),
                Ok((0, true))
            );
        }
        assert_eq!(
            classify_open_result::<()>(Err(io::Error::other("non-os"))).unwrap(),
            None
        );
    }

    #[test]
    fn sliding_window_remaps_across_256_mib_boundary() {
        let path = std::env::temp_dir().join(format!(
            "rotorfs-kernel-advice-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        // A run killed before the remove below leaves the name, and a later
        // process may have its ID: such a file goes first.
        let _ = std::fs::remove_file(&path);
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .open(&path)
            .unwrap();
        std::fs::remove_file(&path).unwrap();
        // Sparse 300 MiB file: only two 4 MiB extents are allocated on disk.
        let file_size = 300 * MIB;
        file.set_len(file_size).unwrap();
        let data = vec![0x5a_u8; (4 * MIB) as usize];
        file.write_all_at(&data, 0).unwrap();
        file.write_all_at(&data, 260 * MIB).unwrap();
        file.sync_all().unwrap();
        let mut win = Window::new(&file, file_size).unwrap();
        // The pages the window queries are clean, so memory pressure could
        // evict them before it looks: wire each through a mapping of its own.
        struct Wired(*mut c_void, usize);
        impl Drop for Wired {
            fn drop(&mut self) {
                // SAFETY: a page this test mapped and wired, unwired and
                // unmapped once.
                unsafe {
                    libc::munlock(self.0, self.1);
                    libc::munmap(self.0, self.1);
                }
            }
        }
        let page = win.page as usize;
        let _wired = [0, 260 * MIB].map(|offset| {
            // SAFETY: an open descriptor and a page-aligned offset inside the
            // file; no reference into the mapping is formed.
            let mapped = unsafe {
                libc::mmap(
                    ptr::null_mut(),
                    page,
                    libc::PROT_READ,
                    libc::MAP_SHARED,
                    file.as_raw_fd(),
                    offset as libc::off_t,
                )
            };
            assert_ne!(mapped, libc::MAP_FAILED, "{}", io::Error::last_os_error());
            let wired = Wired(mapped, page);
            // SAFETY: the page mapped above.
            let locked = unsafe { libc::mlock(mapped, page) };
            assert_eq!(locked, 0, "{}", io::Error::last_os_error());
            wired
        });
        let first = win.query_page(0).unwrap();
        assert_eq!(win.base, 0);
        assert_ne!(first & VM_PAGE_QUERY_PAGE_PRESENT, 0);
        assert_eq!(first & VM_PAGE_QUERY_PAGE_SPECULATIVE, 0);
        // Querying past WINDOW_BYTES (256 MiB) slides the mapping window.
        let second = win.query_page(260 * MIB).unwrap();
        assert_eq!(win.base, 256 * MIB);
        assert_ne!(second & VM_PAGE_QUERY_PAGE_PRESENT, 0);
        assert_eq!(second & VM_PAGE_QUERY_PAGE_SPECULATIVE, 0);
    }
}
