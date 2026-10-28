//! The extension's read report: the FSKit read callbacks the volume admits
//! and answers, counted as they start and finish, and the window of about a
//! second the extension logs them over (Extension/RotorFSTelemetry.swift).
//! The counters are relaxed atomics on the read path; the window's lock only
//! orders the reports themselves.
use std::sync::{
    Mutex, PoisonError, TryLockError,
    atomic::{AtomicU64, Ordering::Relaxed},
};

static INTERVAL_CALLBACKS: AtomicU64 = AtomicU64::new(0);
static INTERVAL_BYTES: AtomicU64 = AtomicU64::new(0);
static TOTAL_CALLBACKS: AtomicU64 = AtomicU64::new(0);
static TOTAL_BYTES: AtomicU64 = AtomicU64::new(0);
static ACTIVE: AtomicU64 = AtomicU64::new(0);
static MAXIMUM_ACTIVE: AtomicU64 = AtomicU64::new(0);
static MINIMUM_REQUEST: AtomicU64 = AtomicU64::new(u64::MAX);
static MAXIMUM_REQUEST: AtomicU64 = AtomicU64::new(0);
static LATEST_REQUEST: AtomicU64 = AtomicU64::new(0);
/// Where the current window opened; none before the first one opens.
static WINDOW: Mutex<Option<Window>> = Mutex::new(None);

/// A moment as the report measures it: the raw monotonic clock and the
/// process's CPU time, in seconds.
#[derive(Clone, Copy)]
struct Window {
    wall: f64,
    cpu: f64,
}

fn monotonic_seconds() -> f64 {
    let mut value = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: a clock read into a local timespec.
    unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC_RAW, &mut value) };
    value.tv_sec as f64 + value.tv_nsec as f64 / 1e9
}

/// The process's user and system CPU time, or zero when getrusage fails.
fn process_cpu_seconds() -> f64 {
    // SAFETY: rusage is plain data, filled by getrusage below.
    let mut usage: libc::rusage = unsafe { std::mem::zeroed() };
    // SAFETY: this process's usage into a local record.
    if unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut usage) } != 0 {
        return 0.0;
    }
    let seconds = |time: libc::timeval| time.tv_sec as f64 + time.tv_usec as f64 / 1e6;
    seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

/// A read callback of `length` bytes was admitted. Every 256th one answers
/// true: the extension then logs a report if a second has passed since the
/// last one.
pub(crate) fn started(length: usize) -> bool {
    let length = length as u64;
    let active = ACTIVE.fetch_add(1, Relaxed) + 1;
    MAXIMUM_ACTIVE.fetch_max(active, Relaxed);
    MINIMUM_REQUEST.fetch_min(length, Relaxed);
    MAXIMUM_REQUEST.fetch_max(length, Relaxed);
    LATEST_REQUEST.store(length, Relaxed);
    INTERVAL_CALLBACKS.fetch_add(1, Relaxed);
    (TOTAL_CALLBACKS.fetch_add(1, Relaxed) + 1) & 0xff == 0
}

/// An admitted read callback was answered with `bytes` read, zero for a
/// failure.
pub(crate) fn finished(bytes: usize) {
    INTERVAL_BYTES.fetch_add(bytes as u64, Relaxed);
    TOTAL_BYTES.fetch_add(bytes as u64, Relaxed);
    ACTIVE.fetch_sub(1, Relaxed);
}

/// One window's report (RotorFSReadReport): its counters, the peak number of
/// reads in flight, the request sizes it saw (zero for none), the totals
/// since the process started, and its rates over the window's wall time.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Report {
    callbacks: u64,
    bytes: u64,
    request_minimum: u64,
    request_maximum: u64,
    request_latest: u64,
    maximum_concurrency: u64,
    total_callbacks: u64,
    total_bytes: u64,
    callbacks_per_second: f64,
    gigabytes_per_second: f64,
    cpu_percent: f64,
}

core_layout! {
    RotorFSReadReport(Report): size 88, align 8 {
        callbacks: 0,
        bytes: 8,
        requestMinimum = request_minimum: 16,
        requestMaximum = request_maximum: 24,
        requestLatest = request_latest: 32,
        maximumConcurrency = maximum_concurrency: 40,
        totalCallbacks = total_callbacks: 48,
        totalBytes = total_bytes: 56,
        callbacksPerSecond = callbacks_per_second: 64,
        gigabytesPerSecond = gigabytes_per_second: 72,
        cpuPercent = cpu_percent: 80,
    }
}

/// Opens the report's first window, unless one is open already.
#[unsafe(no_mangle)]
pub extern "C" fn RotorFSReadReportOpen() {
    let mut window = WINDOW.lock().unwrap_or_else(PoisonError::into_inner);
    if window.is_none() {
        *window = Some(Window {
            wall: monotonic_seconds(),
            cpu: process_cpu_seconds(),
        });
    }
}

/// Closes the current window into `report` and opens the next, when a report
/// is due: when `force` asks for one, or once a second has passed since the
/// window opened. Without `force`, a report another thread is taking is not
/// waited for. A first report opens the first window and covers nothing.
///
/// # Safety
/// `report` is writable for one report.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReadReportTake(force: bool, report: *mut Report) -> bool {
    let mut window = if force {
        WINDOW.lock().unwrap_or_else(PoisonError::into_inner)
    } else {
        match WINDOW.try_lock() {
            Ok(window) => window,
            Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
            Err(TryLockError::WouldBlock) => return false,
        }
    };
    let wall = monotonic_seconds();
    let opened = window.map_or(wall, |opened| opened.wall);
    let elapsed = wall - opened;
    if !force && elapsed < 1.0 {
        if window.is_none() {
            *window = Some(Window {
                wall,
                cpu: process_cpu_seconds(),
            });
        }
        return false;
    }
    let callbacks = INTERVAL_CALLBACKS.swap(0, Relaxed);
    let bytes = INTERVAL_BYTES.swap(0, Relaxed);
    let maximum_concurrency = MAXIMUM_ACTIVE.swap(ACTIVE.load(Relaxed), Relaxed);
    let minimum = MINIMUM_REQUEST.swap(u64::MAX, Relaxed);
    let maximum = MAXIMUM_REQUEST.swap(0, Relaxed);
    let cpu = process_cpu_seconds();
    let spent = window.map_or(0.0, |opened| cpu - opened.cpu);
    let rate = |value: f64| if elapsed > 0.0 { value / elapsed } else { 0.0 };
    let value = Report {
        callbacks,
        bytes,
        request_minimum: if minimum == u64::MAX { 0 } else { minimum },
        request_maximum: maximum,
        request_latest: LATEST_REQUEST.load(Relaxed),
        maximum_concurrency,
        total_callbacks: TOTAL_CALLBACKS.load(Relaxed),
        total_bytes: TOTAL_BYTES.load(Relaxed),
        callbacks_per_second: rate(callbacks as f64),
        gigabytes_per_second: rate(bytes as f64) / 1e9,
        cpu_percent: rate(spent) * 100.0,
    };
    *window = Some(Window { wall, cpu });
    drop(window);
    // SAFETY: the caller's writable report.
    unsafe { report.write(value) };
    true
}

#[cfg(test)]
#[path = "read_report_tests.rs"]
mod tests;
