//! Byte-mapping and concurrency assertions over striped lane reads.
use super::*;
use crate::protocol;
use std::{
    cell::{Cell, RefCell},
    ptr,
    sync::{
        Condvar, LazyLock, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};
/// How long a lane's job waits at a barrier for the others: only a guard
/// against a hang, as each runs on a thread of its own.
const GUARD: Duration = Duration::from_secs(60);
fn pattern(offset: u64) -> u8 {
    offset.wrapping_mul(31).wrapping_add(offset / 257) as u8
}
/// pattern() repeats every 257 * 256 bytes, so any range up to a stripe is
/// one slice of a run computed once: reads copy it and checks compare with it.
fn patterned(offset: u64, length: usize) -> &'static [u8] {
    const PERIOD: u64 = 257 * 256;
    static RUN: LazyLock<Vec<u8>> = LazyLock::new(|| {
        (0..PERIOD + TLShareReadStripeBytes as u64)
            .map(pattern)
            .collect()
    });
    let at = (offset % PERIOD) as usize;
    &RUN[at..at + length]
}
#[test]
fn read_mapping_bounds_admission_and_partial_failure() {
    let stripe = TLShareReadStripeBytes as u64;
    let capacity = (3 * stripe + 41) as usize;
    for lanes in 1..=MAX_LANES as u32 {
        let size = (lanes as u64 * 3 + 1) * stripe + 13;
        for offset in [
            0,
            stripe - 7,
            stripe + 5,
            lanes as u64 * stripe - 1,
            size - 13,
            i64::MAX as u64 - 19,
        ] {
            let size = if offset > size { i64::MAX as u64 } else { size };
            let length = capacity.min((size - offset) as usize);
            let mut starts = [0; MAX_LANES];
            let mut demands = [0; MAX_LANES];
            for physical_stripe in offset / stripe..=(offset + length as u64 - 1) / stripe {
                let low = offset.max(physical_stripe * stripe);
                let high = (offset + length as u64).min((physical_stripe + 1) * stripe);
                let lane = (physical_stripe % lanes as u64) as usize;
                if demands[lane] == 0 {
                    starts[lane] =
                        physical_stripe / lanes as u64 * stripe + low - physical_stripe * stripe;
                }
                demands[lane] += (high - low) as usize;
            }
            let prepared = Cell::new(0);
            let completed = Cell::new(0);
            let mut buffer = vec![0xa5; length + 16];
            // SAFETY: output has length writable bytes; closures are synchronous and never retain it.
            let result = unsafe {
                read(
                    |lane, size, start, demand| {
                        assert_eq!(lane, prepared.get());
                        prepared.set(lane + 1);
                        assert_eq!(completed.get(), 0);
                        assert_eq!(
                            size,
                            lane_size(
                                if offset > (lanes as u64 * 3 + 1) * stripe + 13 {
                                    i64::MAX as u64
                                } else {
                                    (lanes as u64 * 3 + 1) * stripe + 13
                                },
                                lanes,
                                lane
                            )
                        );
                        assert_eq!(
                            (start, demand),
                            (starts[lane as usize], demands[lane as usize])
                        );
                        0
                    },
                    |lane, logical, out, n| {
                        assert_eq!(prepared.get(), lanes);
                        let physical = (logical / stripe * lanes as u64 + lane as u64) * stripe
                            + logical % stripe;
                        assert_eq!(physical, offset + completed.get() as u64);
                        assert!(n <= length - completed.get());
                        assert!(n as u64 <= stripe - physical % stripe);
                        std::slice::from_raw_parts_mut(out, n)
                            .copy_from_slice(patterned(physical, n));
                        completed.set(completed.get() + n);
                        0
                    },
                    lanes,
                    size,
                    offset,
                    buffer.as_mut_ptr().add(8),
                    length,
                )
            };
            assert_eq!(result, 0);
            assert_eq!(completed.get(), length);
            for (i, chunk) in buffer[8..length + 8].chunks(stripe as usize).enumerate() {
                assert!(chunk == patterned(offset + i as u64 * stripe, chunk.len()));
            }
            assert!(
                buffer[..8]
                    .iter()
                    .chain(&buffer[length + 8..])
                    .all(|b| *b == 0xa5)
            );
        }
        for failed in 0..lanes {
            let prepared = Cell::new(0);
            let mut b = 0;
            // SAFETY: one-byte output remains live; admission failure prevents reading.
            let result = unsafe {
                read(
                    |lane, _, _, _| {
                        assert_eq!(lane, prepared.get());
                        prepared.set(lane + 1);
                        if lane == failed { libc::EBUSY } else { 0 }
                    },
                    |_, _, _, _| panic!("read before all lanes admitted"),
                    lanes,
                    size,
                    1,
                    &mut b,
                    1,
                )
            };
            assert_eq!((result, prepared.get()), (libc::EBUSY, failed + 1));
        }
        let reads = Cell::new(0);
        let mut b = [0xa5; 2];
        // SAFETY: disjoint output subranges remain live across serial reads; second read fails before mutation.
        let result = unsafe {
            read(
                |_, _, _, _| 0,
                |_, _, out, n| {
                    assert_eq!(n, 1);
                    let call = reads.get();
                    reads.set(call + 1);
                    if call == 1 {
                        libc::ECONNRESET
                    } else {
                        *out = 17;
                        0
                    }
                },
                lanes,
                size,
                stripe - 1,
                b.as_mut_ptr(),
                2,
            )
        };
        assert_eq!((result, reads.get(), b), (libc::ECONNRESET, 2, [17, 0xa5]));
    }
    for (lanes, size, offset, length, null, expected) in [
        (1, 0, 0, 0, true, 0),
        (1, 10, 10, 0, true, 0),
        (0, 1, 0, 1, false, libc::EINVAL),
        (5, 1, 0, 1, false, libc::EINVAL),
        (1, 1, 0, 1, true, libc::EINVAL),
        (1, 1, 2, 0, false, libc::EINVAL),
        (1, u64::MAX, 0, 1, false, libc::EINVAL),
        (1, 1, 0, usize::MAX, false, libc::EINVAL),
    ] {
        let mut byte = 0;
        // SAFETY: invalid ranges must reject before callbacks; valid empty ranges touch nothing.
        assert_eq!(
            // SAFETY: invalid or empty ranges invoke no callback and borrow no bytes.
            unsafe {
                read(
                    |_, _, _, _| panic!("prepare"),
                    |_, _, _, _| panic!("read"),
                    lanes,
                    size,
                    offset,
                    if null { ptr::null_mut() } else { &mut byte },
                    length,
                )
            },
            expected
        );
    }
}
#[test]
fn write_submission_failure_joins_all_and_primary_stays_on_caller() {
    for lanes in 1..=MAX_LANES as u32 {
        for length in [
            1,
            TLSharePayloadBytes as u64,
            TLSharePayloadBytes as u64 + 1,
            3 * TLSharePayloadBytes as u64 + 137,
            TLShareMaximumWriteBytes as u64,
        ] {
            let count = (lanes as u64).min(length.div_ceil(TLSharePayloadBytes as u64)) as usize;
            for kind in 0..5 {
                for failed in 0..count {
                    if kind == 4 && failed == 0 {
                        continue;
                    }
                    let caller = std::thread::current().id();
                    let parts = Mutex::new(Vec::new());
                    let jobs = RefCell::new(Vec::new());
                    let joined = Cell::new(0);
                    let barrier = (Mutex::new(0), Condvar::new());
                    let completed = AtomicUsize::new(0);
                    let mask = AtomicUsize::new(0);
                    let submitted = Cell::new(0);
                    let offset = i64::MAX as u64 - length;
                    // SAFETY: every submitted thread is joined before returning; distinct jobs use
                    // only mutex/atomic shared state and retain no stack or output pointers afterward.
                    let result = unsafe {
                        write(
                            |lane, start, n| {
                                let mut parts = parts.lock().unwrap();
                                assert_eq!(lane as usize, parts.len());
                                assert_eq!(submitted.get(), 0);
                                assert!(n > 0 && n <= length as usize - start);
                                assert_eq!(start, parts.iter().map(|(_, n)| n).sum::<usize>());
                                if lane as usize + 1 == count {
                                    assert_eq!(start + n, length as usize);
                                } else {
                                    assert_eq!(n as u64 % TLSharePayloadBytes as u64, 0);
                                }
                                parts.push((start, n));
                            },
                            |lane, at, n, written| {
                                let parts = parts.lock().unwrap();
                                assert_eq!(parts.len(), count);
                                assert_eq!(
                                    (at, n),
                                    (
                                        offset + parts[lane as usize].0 as u64,
                                        parts[lane as usize].1
                                    )
                                );
                                drop(parts);
                                assert_eq!(lane == 0, std::thread::current().id() == caller);
                                assert_eq!(
                                    mask.fetch_or(1 << lane, Ordering::AcqRel) & (1 << lane),
                                    0
                                );
                                if kind != 4 {
                                    let mut arrived = barrier.0.lock().unwrap();
                                    *arrived += 1;
                                    barrier.1.notify_all();
                                    let (arrived, waited) = barrier
                                        .1
                                        .wait_timeout_while(arrived, GUARD, |arrived| {
                                            *arrived != count
                                        })
                                        .unwrap();
                                    assert!(
                                        !waited.timed_out(),
                                        "{} of {count} lanes reached the barrier within {GUARD:?}",
                                        *arrived
                                    );
                                }
                                *written = n - usize::from(kind == 2 && lane as usize == failed)
                                    + usize::from(kind == 3 && lane as usize == failed);
                                completed.fetch_add(1, Ordering::Release);
                                if kind == 1 && lane as usize == failed {
                                    libc::ENOSPC
                                } else {
                                    0
                                }
                            },
                            |lane, job, context| {
                                assert_eq!(parts.lock().unwrap().len(), count);
                                assert_eq!(lane as usize, submitted.get() + 1);
                                assert_eq!(joined.get(), 0);
                                if kind == 4 && lane as usize == failed {
                                    return libc::EAGAIN;
                                }
                                let address = context as usize;
                                jobs.borrow_mut()
                                    .push(std::thread::spawn(move || job(address as *mut c_void)));
                                submitted.set(submitted.get() + 1);
                                0
                            },
                            || {
                                assert_eq!(joined.replace(1), 0);
                                for job in jobs.borrow_mut().drain(..) {
                                    job.join().unwrap();
                                }
                            },
                            lanes,
                            offset,
                            length as usize,
                        )
                    };
                    let error = match kind {
                        0 => 0,
                        1 => libc::ENOSPC,
                        4 => libc::EAGAIN,
                        _ => libc::EIO,
                    };
                    assert_eq!(
                        (result.error, result.lanes, joined.get()),
                        (error, count as u32, 1)
                    );
                    assert_eq!(
                        result.failed_lane,
                        if kind == 0 || kind == 4 {
                            u32::MAX
                        } else {
                            failed as u32
                        }
                    );
                    assert_eq!(
                        completed.load(Ordering::Acquire),
                        if kind == 4 { failed - 1 } else { count }
                    );
                    assert_eq!(
                        mask.load(Ordering::Acquire),
                        if kind == 4 {
                            (1 << failed) - 2
                        } else {
                            (1 << count) - 1
                        }
                    );
                    assert_eq!(
                        submitted.get(),
                        if kind == 4 { failed - 1 } else { count - 1 }
                    );
                }
            }
        }
    }
    for (lanes, offset, length) in [
        (0, 0, 1),
        (5, 0, 1),
        (1, 0, 0),
        (1, 0, TLShareMaximumWriteBytes as usize + 1),
        (1, 0, usize::MAX),
        (1, i64::MAX as u64, 1),
    ] {
        // SAFETY: invalid geometry must reject without submitting or borrowing payloads.
        assert_eq!(
            // SAFETY: invalid or empty ranges invoke no callback and borrow no bytes.
            unsafe {
                write(
                    |_, _, _| panic!("prepare"),
                    |_, _, _, _| panic!("write"),
                    |_, _, _| panic!("start"),
                    || panic!("join"),
                    lanes,
                    offset,
                    length,
                )
            }
            .error,
            libc::EINVAL
        );
    }
}
/// A lane final: generation at 32, size at 48, allocated at 56.
fn final_response(generation: u64, size: u64, allocated: u64) -> Option<Response> {
    let mut wire = [0; size_of::<protocol::TLShareResponseWire>()];
    for (at, value) in [(32, generation), (48, size), (56, allocated)] {
        wire[at..at + 8].copy_from_slice(&value.to_be_bytes());
    }
    Some(Response(wire))
}
fn attributes(merged: Option<&Response>) -> Option<(u64, u64, u64)> {
    merged.map(|r| (r.u64(32), r.u64(48), r.u64(56)))
}
#[test]
fn merge_finals_takes_the_highest_generation_and_rejects_missing_lanes() {
    // Pure writes: the lane that committed last stat-ed every lane's data, so
    // its attributes are the field-wise maximum, whatever the lane order.
    for order in [[0, 1, 2], [2, 0, 1], [1, 2, 0]] {
        let lanes: Vec<_> = order
            .iter()
            .map(|&n| final_response(10 + n, 100 * (n + 1), 4096 * (n + 1)))
            .collect();
        assert_eq!(attributes(merge_finals(&lanes)), Some((12, 300, 3 * 4096)));
    }
    // A file truncated by another writer between two lane commits: the
    // latest stat wins, never an older, larger size.
    let truncated = [
        final_response(7, 1 << 30, 1 << 30),
        final_response(8, 10, 4096),
    ];
    assert_eq!(attributes(merge_finals(&truncated)), Some((8, 10, 4096)));
    assert_eq!(
        attributes(merge_finals(&truncated[..1])),
        Some((7, 1 << 30, 1 << 30))
    );
    // A lane that reported success without a final makes the batch uncertain.
    for missing in 0..3 {
        let mut lanes = vec![
            final_response(1, 1, 1),
            final_response(2, 2, 2),
            final_response(3, 3, 3),
        ];
        lanes[missing] = None;
        assert!(merge_finals(&lanes).is_none());
    }
    assert!(merge_finals(&[]).is_none());
}
