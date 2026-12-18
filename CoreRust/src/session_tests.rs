//! The reader monitor: one holder at a time, a second entry by its holder
//! refused, and the hold visible only to the holder; and, not gated, what an
//! entry and exit cost beside objc_sync_enter and objc_sync_exit on an
//! NSObject.
use super::*;
use std::{
    ffi::{c_char, c_void},
    hint::black_box,
    panic,
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};

/// How long a test waits for another thread: only a guard against a hang.
const GUARD: Duration = Duration::from_secs(60);

#[test]
fn the_holder_cannot_enter_again_and_another_thread_waits_for_it() {
    let monitor = Arc::new(Monitor::counting());
    let held = monitor.enter();
    assert!(monitor.held());
    // A second entry by the holder is refused before it could deadlock, and
    // the hold stands.
    let again = panic::catch_unwind(panic::AssertUnwindSafe(|| drop(monitor.enter())));
    assert!(again.is_err());
    assert!(monitor.held());
    let (entered, waiting) = mpsc::channel();
    let other = Arc::clone(&monitor);
    let thread = thread::spawn(move || {
        assert!(!other.held());
        let _held = other.enter();
        assert!(other.held());
        entered.send(()).unwrap();
    });
    // The other thread found the monitor held and waits for it: it has not
    // entered.
    let deadline = Instant::now() + GUARD;
    while monitor.waiters() == 0 {
        assert!(
            Instant::now() < deadline,
            "the other thread did not wait for the monitor within {GUARD:?}"
        );
        thread::sleep(Duration::from_millis(1));
    }
    assert_eq!(waiting.try_recv(), Err(mpsc::TryRecvError::Empty));
    drop(held);
    assert!(!monitor.held());
    waiting.recv_timeout(GUARD).unwrap_or_else(|error| {
        panic!("the other thread did not enter the released monitor within {GUARD:?}: {error:?}")
    });
    thread.join().unwrap();
    drop(monitor.enter());
}

#[link(name = "objc")]
unsafe extern "C" {
    fn objc_getClass(name: *const c_char) -> *mut c_void;
    fn class_createInstance(class: *mut c_void, extra: usize) -> *mut c_void;
    fn object_dispose(object: *mut c_void) -> *mut c_void;
    fn objc_sync_enter(object: *mut c_void) -> i32;
    fn objc_sync_exit(object: *mut c_void) -> i32;
}

/// Nanoseconds per entry and exit of `enter_exit`, run `rounds` times on each
/// of `threads` threads at once.
fn cost(threads: usize, rounds: u32, enter_exit: impl Fn() + Sync) -> f64 {
    let start = Instant::now();
    thread::scope(|scope| {
        for _ in 0..threads {
            scope.spawn(|| {
                for _ in 0..rounds {
                    enter_exit();
                }
            });
        }
    });
    start.elapsed().as_nanos() as f64 / (rounds as f64 * threads as f64)
}

/// A measurement, run by hand:
/// `cargo test --release --lib -- --ignored --nocapture monitor_entry_cost`.
#[test]
#[ignore = "a measurement, not a check"]
fn monitor_entry_cost() {
    const ROUNDS: u32 = 5_000_000;
    let monitor = Monitor::new();
    // SAFETY: NSObject is libobjc's root class; the instance is disposed below.
    let object = unsafe { class_createInstance(objc_getClass(c"NSObject".as_ptr()), 0) };
    assert!(!object.is_null());
    struct Object(*mut c_void);
    // SAFETY: objc_sync locks are thread-safe on a live object.
    unsafe impl Sync for Object {}
    let object = Object(object);
    let rust = || drop(black_box(&monitor).enter());
    let objc = || {
        // SAFETY: a live object, entered and left on this thread.
        unsafe {
            objc_sync_enter(black_box(&object).0);
            objc_sync_exit(object.0);
        }
    };
    for threads in [1, 2, 4] {
        // One warm pass each, then the measured one.
        cost(threads, ROUNDS / 10, rust);
        cost(threads, ROUNDS / 10, objc);
        let rust = cost(threads, ROUNDS, rust);
        let objc = cost(threads, ROUNDS, objc);
        eprintln!(
            "reader monitor, {threads} thread(s): Rust Monitor {rust:.1} ns, objc_sync {objc:.1} ns per entry and exit"
        );
    }
    // SAFETY: the instance class_createInstance made, used no more.
    unsafe { object_dispose(object.0) };
}
