//! The raw monotonic clock and the 1 ms proof pause, as the library's tests
//! see them. This test binary defines clock_gettime and usleep, so the static
//! linker binds every call in it to these definitions, the verbs runtime's
//! and std's alike. Each forwards to libSystem's through dlsym(RTLD_NEXT)
//! unless the calling thread armed a fake: then a read of CLOCK_MONOTONIC_RAW
//! answers the fake clock's seconds, and a usleep calls the fake pause and
//! does not sleep. Every other thread and every other clock is untouched, so
//! the tests that run beside it see the real ones.
use std::{
    cell::Cell,
    ffi::{CStr, c_int, c_void},
    sync::atomic::{AtomicPtr, Ordering},
};

thread_local! {
    static CLOCK: Cell<Option<fn() -> f64>> = const { Cell::new(None) };
    static PAUSE: Cell<Option<fn()>> = const { Cell::new(None) };
}

/// This thread's fakes, which stop answering when this drops.
#[must_use]
pub(crate) struct Armed;
impl Drop for Armed {
    fn drop(&mut self) {
        CLOCK.set(None);
        PAUSE.set(None);
    }
}
/// Answers this thread's CLOCK_MONOTONIC_RAW reads with `clock`, in seconds,
/// and, with `pause`, calls it for each usleep instead of sleeping.
pub(crate) fn arm(clock: fn() -> f64, pause: Option<fn()>) -> Armed {
    CLOCK.set(Some(clock));
    PAUSE.set(pause);
    Armed
}

/// libSystem's definition of `name`, looked up once into `cache`. A race
/// only stores the same pointer twice.
fn system(cache: &AtomicPtr<c_void>, name: &CStr) -> *mut c_void {
    let mut function = cache.load(Ordering::Relaxed);
    if function.is_null() {
        // SAFETY: a terminated symbol name; RTLD_NEXT searches the images
        // loaded after this one, where libSystem defines it.
        function = unsafe { libc::dlsym(libc::RTLD_NEXT, name.as_ptr()) };
        assert!(!function.is_null(), "{name:?} is not in libSystem");
        cache.store(function, Ordering::Relaxed);
    }
    function
}

/// Darwin's clock_gettime, or this thread's fake clock for
/// CLOCK_MONOTONIC_RAW.
///
/// # Safety
/// clock_gettime's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn clock_gettime(clock: libc::clockid_t, value: *mut libc::timespec) -> c_int {
    if clock == libc::CLOCK_MONOTONIC_RAW
        && let Some(fake) = CLOCK.get()
    {
        let seconds = fake();
        let whole = seconds.floor();
        let nanoseconds = ((seconds - whole) * 1e9).round() as i64;
        let (whole, nanoseconds) = if nanoseconds >= 1_000_000_000 {
            (whole as i64 + 1, nanoseconds - 1_000_000_000)
        } else {
            (whole as i64, nanoseconds)
        };
        // SAFETY: the caller's output record.
        unsafe {
            *value = libc::timespec {
                tv_sec: whole,
                tv_nsec: nanoseconds,
            };
        }
        return 0;
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    // SAFETY: libSystem's clock_gettime has this signature.
    let real: unsafe extern "C" fn(libc::clockid_t, *mut libc::timespec) -> c_int =
        unsafe { std::mem::transmute(system(&REAL, c"clock_gettime")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(clock, value) }
}

/// Darwin's usleep, or this thread's fake pause.
///
/// # Safety
/// usleep's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn usleep(microseconds: libc::useconds_t) -> c_int {
    if let Some(pause) = PAUSE.get() {
        pause();
        return 0;
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    // SAFETY: libSystem's usleep has this signature.
    let real: unsafe extern "C" fn(libc::useconds_t) -> c_int =
        unsafe { std::mem::transmute(system(&REAL, c"usleep")) };
    // SAFETY: the caller's argument, forwarded unchanged.
    unsafe { real(microseconds) }
}
