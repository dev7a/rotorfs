//! A few independent CPU-bound iterations on libdispatch's worker pool.
use std::ffi::c_void;

unsafe extern "C" {
    fn dispatch_apply_f(
        iterations: usize,
        queue: *mut c_void,
        context: *mut c_void,
        work: unsafe extern "C" fn(*mut c_void, usize),
    );
}

unsafe extern "C" fn iteration<F: Fn(usize)>(context: *mut c_void, index: usize) {
    // SAFETY: apply() lends its closure until dispatch_apply_f returns, which
    // happens only after every iteration has returned.
    unsafe { (*context.cast::<F>())(index) }
}

/// Below this many bytes of work, waking other threads costs more than the
/// work: small reads' groups copy on the caller.
const PARALLEL_BYTES: usize = 256 << 10;

/// Calls `work(index)` once for every index below `count` and returns after
/// all calls return. When the calls touch at least PARALLEL_BYTES together,
/// several indices run at once on the caller's QoS (DISPATCH_APPLY_AUTO);
/// otherwise they all run on the caller.
///
/// # Safety
/// `work` must be sound to call from several threads at once, each call with a
/// distinct index. It must not panic: a panic cannot cross the native pool.
pub(crate) unsafe fn apply<F: Fn(usize)>(count: usize, bytes: usize, work: F) {
    match count {
        0 => {}
        _ if count == 1 || bytes < PARALLEL_BYTES => (0..count).for_each(work),
        _ => {
            // SAFETY: the closure outlives this synchronous call; the caller
            // guarantees concurrent calls with distinct indices are sound.
            unsafe {
                dispatch_apply_f(
                    count,
                    std::ptr::null_mut(),
                    (&raw const work).cast_mut().cast(),
                    iteration::<F>,
                )
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[test]
    fn every_index_runs_once_before_return() {
        for count in [0, 1, 2, 3, 12] {
            let seen: Vec<AtomicUsize> = (0..count).map(|_| AtomicUsize::new(0)).collect();
            // SAFETY: each call touches only its own atomic.
            unsafe {
                apply(count, PARALLEL_BYTES, |index| {
                    _ = seen[index].fetch_add(1, Ordering::Relaxed)
                })
            };
            assert!(
                seen.iter().all(|s| s.load(Ordering::Relaxed) == 1),
                "{count}"
            );
        }
    }

    #[test]
    fn small_work_stays_on_the_caller() {
        let caller = std::thread::current().id();
        let away = AtomicUsize::new(0);
        // SAFETY: each call only compares thread identities.
        unsafe {
            apply(12, PARALLEL_BYTES - 1, |_| {
                if std::thread::current().id() != caller {
                    away.fetch_add(1, Ordering::Relaxed);
                }
            })
        };
        assert_eq!(away.load(Ordering::Relaxed), 0);
    }
}
