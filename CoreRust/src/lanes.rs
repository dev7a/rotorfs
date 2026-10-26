//! Whole client lane coordination. GCD remains only the native executor; no
//! thread is created per transfer, and all borrowed jobs are joined here.
use crate::{
    protocol::{
        TLShareMaximumReadLanes, TLShareMaximumWriteBytes, TLSharePayloadBytes,
        TLShareReadStripeBytes,
    },
    response::Response,
};
use std::{
    ffi::{c_int, c_void},
    sync::atomic::{AtomicI32, Ordering},
};

const MAX_LANES: usize = TLShareMaximumReadLanes as usize;

pub(crate) fn lane_size(size: u64, lanes: u32, lane: u32) -> u64 {
    let round = u64::from(lanes) * TLShareReadStripeBytes as u64;
    size / round * TLShareReadStripeBytes as u64
        + (size % round)
            .saturating_sub(u64::from(lane) * TLShareReadStripeBytes as u64)
            .min(TLShareReadStripeBytes as u64)
}

pub(crate) fn read_part(physical: u64, remaining: usize, lanes: u32) -> (usize, u64, usize) {
    let stripe = physical / TLShareReadStripeBytes as u64;
    let within = physical % TLShareReadStripeBytes as u64;
    (
        (stripe % u64::from(lanes)) as usize,
        stripe / u64::from(lanes) * TLShareReadStripeBytes as u64 + within,
        remaining.min((TLShareReadStripeBytes as u64 - within) as usize),
    )
}

/// # Safety
/// The family retains each lane throughout serial preparation/reads. Output is
/// exclusively borrowed and initialized only by complete reads; no borrow escapes.
pub(crate) unsafe fn read(
    prepare: impl Fn(u32, u64, u64, usize) -> c_int,
    read: impl Fn(u32, u64, *mut u8, usize) -> c_int,
    lanes: u32,
    file_size: u64,
    offset: u64,
    buffer: *mut u8,
    length: usize,
) -> c_int {
    if lanes == 0
        || lanes as usize > MAX_LANES
        || file_size > i64::MAX as u64
        || offset > file_size
        || length as u64 > file_size - offset
        || length > isize::MAX as usize
        || (buffer.is_null() && length != 0)
    {
        return libc::EINVAL;
    }
    if length == 0 {
        return 0;
    }
    let mut starts = [0; MAX_LANES];
    let mut demands = [0; MAX_LANES];
    let mut completed = 0;
    while completed < length {
        let (lane, logical, count) =
            read_part(offset + completed as u64, length - completed, lanes);
        if demands[lane] == 0 {
            starts[lane] = logical;
        }
        demands[lane] += count;
        completed += count;
    }
    for lane in 0..lanes {
        // SAFETY: serial callback binds this lane and primes only its demand.
        let error = {
            prepare(
                lane,
                lane_size(file_size, lanes, lane),
                starts[lane as usize],
                demands[lane as usize],
            )
        };
        if error != 0 {
            return error;
        }
    }
    completed = 0;
    while completed < length {
        let (lane, logical, count) =
            read_part(offset + completed as u64, length - completed, lanes);
        // SAFETY: lend only this bounded output range, with no reference to
        // uninitialized bytes and no retained borrow after the callback.
        let error = read(
            lane as u32,
            logical,
            unsafe { buffer.add(completed) },
            count,
        );
        if error != 0 {
            return error;
        }
        completed += count;
    }
    0
}

type Job = unsafe extern "C" fn(*mut c_void);
pub(crate) struct WriteResult {
    pub(crate) error: c_int,
    pub(crate) failed_lane: u32,
    pub(crate) lanes: u32,
}

struct WriteTask<'a, W> {
    write: &'a W,
    lane: u32,
    offset: u64,
    length: usize,
    error: AtomicI32,
}
unsafe extern "C" fn write_task<W: Fn(u32, u64, usize, &mut usize) -> c_int>(context: *mut c_void) {
    // SAFETY: coordinator supplies one live immutable task per submission and
    // joins all jobs before the stack array can move or go out of scope. Its
    // sole mutable field is atomic. Context/callbacks support distinct lanes.
    let task = unsafe { &*context.cast::<WriteTask<'_, W>>() };
    let mut written = 0;
    // SAFETY: native borrows this task's source range and local result through
    // return; each lane executes exactly once and has its own channel/state.
    let mut error = (task.write)(task.lane, task.offset, task.length, &mut written);
    if error == 0 && written != task.length {
        error = libc::EIO;
    }
    task.error.store(error, Ordering::Release);
}

/// # Safety
/// Prepare finishes before any submission. Start invokes its job exactly once
/// asynchronously on success, never on failure. Join waits for every submitted
/// job to return. Source owners and closures remain live through join; distinct
/// lane writes can overlap, and lane zero runs on the caller's thread, under its
/// hold of the primary's monitor. No callback unwinds or retains a job after
/// join. Failed writes are never replayed.
pub(crate) unsafe fn write<W: Fn(u32, u64, usize, &mut usize) -> c_int>(
    prepare: impl Fn(u32, usize, usize),
    write: W,
    start: impl Fn(u32, Job, *mut c_void) -> c_int,
    join: impl Fn(),
    lanes: u32,
    offset: u64,
    length: usize,
) -> WriteResult {
    let mut result = WriteResult {
        error: libc::EINVAL,
        failed_lane: u32::MAX,
        lanes: 0,
    };
    if lanes == 0
        || lanes as usize > MAX_LANES
        || length == 0
        || length as u64 > TLShareMaximumWriteBytes as u64
        || offset > i64::MAX as u64 - length as u64
    {
        return result;
    }
    let chunks = (length as u64).div_ceil(TLSharePayloadBytes as u64);
    let count = u64::from(lanes).min(chunks);
    let tasks: [WriteTask<'_, W>; MAX_LANES] = std::array::from_fn(|lane| {
        let start =
            ((lane as u64 * chunks / count) * TLSharePayloadBytes as u64).min(length as u64);
        let end =
            (((lane as u64 + 1) * chunks / count) * TLSharePayloadBytes as u64).min(length as u64);
        WriteTask {
            write: &write,
            lane: lane as u32,
            offset: offset + start,
            length: (end - start) as usize,
            error: AtomicI32::new(0),
        }
    });
    result.lanes = count as u32;
    result.error = 0;
    for task in &tasks[..count as usize] {
        // SAFETY: serial preparation, bounded disjoint source parts. No jobs
        // have started and all native source owners remain alive until return.
        prepare(task.lane, (task.offset - offset) as usize, task.length);
    }
    for task in &tasks[1..count as usize] {
        // SAFETY: shared task addresses remain stable through the join. A
        // failed submission never retains the pointer or invokes the job.
        result.error = {
            start(
                task.lane,
                write_task::<W>,
                (task as *const WriteTask<'_, W>).cast_mut().cast(),
            )
        };
        if result.error != 0 {
            break;
        }
    }
    if result.error == 0 {
        // SAFETY: the primary runs synchronously under its caller's operation
        // lock; auxiliary tasks use distinct lanes and atomic result slots.
        unsafe { write_task::<W>((&tasks[0] as *const WriteTask<'_, W>).cast_mut().cast()) };
    }
    // SAFETY: unconditional join, even if submission or a lane failed. Native
    // guarantees every borrowed callback has returned before this does.
    join();
    if result.error == 0 {
        for task in &tasks[..count as usize] {
            let error = task.error.load(Ordering::Acquire);
            if error != 0 {
                result.error = error;
                result.failed_lane = task.lane;
                break;
            }
        }
    }
    result
}

/// The attributes of a parallel write: the lane final with the highest
/// generation. Its commit advanced the generation inside the stat critical
/// section after its own data landed, so it stat-ed after every other lane's
/// commit. None when a lane has no final.
pub(crate) fn merge_finals(finals: &[Option<Response>]) -> Option<&Response> {
    let mut merged: Option<&Response> = None;
    for last in finals {
        let last = last.as_ref()?;
        if merged.is_none_or(|m| last.u64(32) > m.u64(32)) {
            merged = Some(last);
        }
    }
    merged
}

#[cfg(test)]
#[path = "lanes_tests.rs"]
mod tests;
