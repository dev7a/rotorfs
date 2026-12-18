//! libSystem's clocks in nanoseconds, through clock_gettime_nsec_np, which
//! libc does not declare. It is not clock_gettime, which the test binaries
//! that fake one thread's raw monotonic clock define, so a faked
//! clock_gettime never moves these reads. The reader session's test binary
//! defines this function as well, to hold the raw clock still, and so do the
//! Swift suites that compile Tests/RotorFSVolumeConcurrencyHooks.swift, to
//! hold it for a lost lane's settle.
unsafe extern "C" {
    fn clock_gettime_nsec_np(clock: libc::clockid_t) -> u64;
}

/// `clock`'s time in nanoseconds, or 0 for a clock Darwin does not have.
pub(crate) fn nanoseconds(clock: libc::clockid_t) -> u64 {
    // SAFETY: a clock read with no memory argument.
    unsafe { clock_gettime_nsec_np(clock) }
}
