//! Writes across a read-lane family and the reads it stripes: a parallel
//! write's assembly on every lane at once with a lane's partial commit, its
//! accounting from the lanes' final answers, and a striped read's assembly
//! with a lane that fails. The bounds of a write's layout are
//! CoreRust/src/buffers_tests.rs's.
use crate::{
    big_endian::{put_u32, put_u64, u64_at},
    broker::{Spy, install},
    core::Options,
    hooks::{POLL_MILLISECONDS, POLL_PACE, poll_pace},
    lifetime::Family,
    peer::{File, eventually, page, remove_scratch, scratch},
    tcp::pattern,
};
use rotorfs_core::protocol;
use rotorfs_core::protocol::Downlink;
use std::{
    sync::{Arc, Condvar, Mutex, atomic::Ordering},
    time::{Duration, Instant},
};

unsafe extern "C" {
    fn qos_class_self() -> u32;
}
const USER_INITIATED: u32 = libc::qos_class_t::QOS_CLASS_USER_INITIATED as u32;
const PAYLOAD: u64 = protocol::TLSharePayloadBytes as u64;
const STRIPE: u64 = protocol::TLShareReadStripeBytes as u64;
fn code<T>(failure: Option<(i32, T)>) -> Option<i32> {
    failure.map(|(code, _)| code)
}
/// The file the cases write, behind handle 123.
fn file(size: u64) -> Vec<File> {
    vec![File {
        path: b"/file",
        handle: 123,
        size,
    }]
}
/// A FINAL for `write` with `status`, committing `transferred` bytes of a
/// file of `size` bytes and `allocated` bytes of allocation at `generation`.
fn last(
    write: &rotorfs_core::protocol::Uplink,
    status: i32,
    transferred: u64,
    size: u64,
    allocated: u64,
    generation: u64,
) -> Downlink {
    let mut answer = [0u8; size_of::<protocol::TLShareResponseWire>()];
    put_u32(&mut answer, 0, protocol::TLShareResponseMagic as u32);
    put_u32(&mut answer, 4, protocol::TLShareProtocolVersion as u32);
    put_u32(&mut answer, 8, status as u32);
    put_u32(&mut answer, 12, protocol::TLShareItemTypeFile as u32);
    put_u64(&mut answer, 16, write.request);
    put_u64(&mut answer, 24, write.handle);
    put_u64(&mut answer, 32, generation);
    put_u64(&mut answer, 40, transferred);
    put_u64(&mut answer, 48, size);
    put_u64(&mut answer, 56, allocated);
    Downlink::last(write.request, false, answer)
}

/// What a family's lane servers share: the file they write into, the lanes
/// whose WRITEs have arrived and committed, and the lane that commits only
/// half of its range and refuses the rest (ENOSPC).
struct Group {
    state: Mutex<(Vec<u8>, usize, usize)>,
    changed: Condvar,
    lanes: usize,
    failing: Option<usize>,
}
impl Group {
    /// Lane `lane`'s server: it checks its data arrived as sent, holds its
    /// answer until every lane's WRITE has arrived, so each lane's write is
    /// in flight at once, then commits into the file and answers its FINAL
    /// with the attributes, as the share server does. An auxiliary lane's
    /// job runs at user-initiated, as the primary's stream does.
    fn answer(
        self: &Arc<Self>,
        lane: usize,
    ) -> impl FnMut(&protocol::Uplink, &[protocol::WriteExtent], u64, &[u8]) -> Downlink + Send + 'static
    {
        let group = Arc::clone(self);
        move |write, extents, sent, data| {
            // The table, then the data: one window per lane.
            assert_eq!(
                sent,
                1 + write.length.div_ceil(PAYLOAD),
                "one window per lane"
            );
            if lane > 0 {
                // SAFETY: a query of the calling thread's class.
                assert_eq!(unsafe { qos_class_self() }, USER_INITIATED);
            }
            let mut state = group.state.lock().unwrap();
            state.1 += 1;
            group.changed.notify_all();
            let deadline = Instant::now() + Duration::from_secs(3);
            while !state.1.is_multiple_of(group.lanes) {
                let now = Instant::now();
                assert!(now < deadline, "every lane's WRITE arrived");
                state = group.changed.wait_timeout(state, deadline - now).unwrap().0;
            }
            let failed = group.failing == Some(lane);
            let length = write.length as usize;
            let committed = if failed { length / 2 } else { length };
            // The lane's part of the data fills its ranges in order.
            let mut done = 0;
            for extent in extents {
                let (at, n) = (extent.offset as usize, extent.length as usize);
                assert!(at + n <= state.0.len());
                let n = n.min(committed - done);
                state.0[at..at + n].copy_from_slice(&data[done..done + n]);
                done += n;
            }
            state.2 += 1;
            let size = state.0.len() as u64;
            let status = if failed { libc::ENOSPC } else { 0 };
            last(write, status, committed as u64, size, size, 2)
        }
    }
}

/// A write of scattered ranges longer than a payload is split over the
/// lanes by its data, as a contiguous one: each lane's table names the
/// ranges, or parts of ranges, its part of the data fills, and the file
/// holds every range's bytes.
pub(crate) fn parallel_scattered_write_assembly() {
    POLL_MILLISECONDS.store(60_000, Ordering::SeqCst);
    let range = |offset, length| protocol::WriteExtent { offset, length };
    // The first payload of data is the first range and 100 bytes of the
    // second; the second payload the rest of the second and the third.
    let ranges = [
        range(5 * PAYLOAD + 100, PAYLOAD - 100),
        range(100, PAYLOAD + 50),
        range(3 * PAYLOAD, 30),
    ];
    let size: u64 = ranges.iter().map(|r| r.length).sum();
    let source: Vec<u8> = (0..size)
        .map(|index| (index * 37 + index / 251) as u8)
        .collect();
    let options = Options::rdma(true);
    let family = Family::new(options, 2, file(0));
    let reader = &family.primary;
    assert_eq!(reader.open(b"/file", true).handle, 123);
    let end = 6 * PAYLOAD;
    let group = Arc::new(Group {
        state: Mutex::new((vec![0xa5; end as usize], 0, 0)),
        changed: Condvar::new(),
        lanes: 2,
        failing: None,
    });
    let endpoints = family.endpoints();
    for (lane, endpoint) in endpoints.iter().enumerate() {
        endpoint.answer_writes(group.answer(lane));
    }
    let segments: [&[u8]; 2] = [&source[..77], &source[77..]];
    let written = reader.write_ranges(123, &ranges, &segments, 3 * 4096);
    assert!(written.success && written.error.is_none());
    assert_eq!(written.written, Some(size as usize));
    let state = group.state.lock().unwrap();
    assert_eq!(state.2, 2, "both lanes committed");
    let mut expected = vec![0xa5; end as usize];
    let mut done = 0;
    for r in &ranges {
        let (at, n) = (r.offset as usize, r.length as usize);
        expected[at..at + n].copy_from_slice(&source[done..done + n]);
        done += n;
    }
    assert!(state.0 == expected, "the file holds every range's bytes");
    drop(state);
    reader.quiesce();
    family.control.assert_closed();
    POLL_MILLISECONDS.store(20, Ordering::SeqCst);
}

/// A write longer than a payload is split over every lane of the family,
/// each lane's range in flight at once, with its bytes exact across the
/// source's segments. Its attributes come from the lanes' final answers and
/// the growth it commits from their allocation, once; an overwrite charges
/// nothing again. A lane that commits only part of its range leaves the
/// whole write in doubt: it fails and reports nothing written, the session
/// ends and reports once, the reserved growth is kept, and a second write
/// is refused before any lane is asked. The failing lane's own errno
/// (ENOSPC) is the write's, and the second write finds the handle gone
/// with the session (EBADF). An empty write asks no lane.
pub(crate) fn parallel_write_assembly() {
    POLL_MILLISECONDS.store(60_000, Ordering::SeqCst);
    for count in 2..=4u8 {
        for failing in std::iter::once(None).chain((0..count as usize).map(Some)) {
            let size = u64::from(count) * PAYLOAD + 137;
            let source: Vec<u8> = (0..size)
                .map(|index| (index * 37 + index / 251) as u8)
                .collect();
            let options = Options::rdma(true);
            let family = Family::new(options, count, file(0));
            let reader = &family.primary;
            assert_eq!(reader.open(b"/file", true).handle, 123);
            let group = Arc::new(Group {
                state: Mutex::new((vec![0xa5; size as usize + 37], 0, 0)),
                changed: Condvar::new(),
                lanes: count as usize,
                failing,
            });
            let endpoints = family.endpoints();
            for (lane, endpoint) in endpoints.iter().enumerate() {
                endpoint.answer_writes(group.answer(lane));
            }
            let spy = install(Spy::new(options.connection));
            let writes = || endpoints.iter().map(|e| e.writes().0).sum::<u32>();
            if count == 2 && failing.is_none() {
                let empty = reader.write(123, 19, &[], 0);
                assert!(empty.success && empty.written.unwrap_or(0) == 0);
                assert!(empty.charge.is_none() && empty.attributes.is_none());
                assert!(writes() == 0 && !reader.failed());
            }
            let segments: [&[u8]; 2] = [&source[..123], &source[123..]];
            let charged = size + 37;
            let written = reader.write(123, 19, &segments, charged);
            {
                let state = group.state.lock().unwrap();
                assert_eq!(state.2, count as usize, "every lane committed");
                assert!(state.0[..19].iter().all(|byte| *byte == 0xa5));
                assert!(
                    state.0[size as usize + 19..]
                        .iter()
                        .all(|byte| *byte == 0xa5)
                );
            }
            assert_eq!(spy.credentials(), 0);
            match failing {
                None => {
                    assert!(written.success && written.error.is_none());
                    assert_eq!(written.written, Some(size as usize));
                    let attributes = written.attributes.expect("the write's attributes");
                    assert_eq!(u64_at(&attributes, 48), size + 37);
                    assert_eq!(written.charge, Some(size + 37));
                    assert_eq!(reader.committed(), size + 37);
                    let state = group.state.lock().unwrap();
                    assert!(
                        state.0[19..19 + size as usize] == source[..],
                        "the file holds the source's bytes"
                    );
                    drop(state);
                    assert_eq!(spy.terminal(), 0);
                    // An overwrite does not charge those blocks again.
                    let again = reader.write(123, 19, &segments, 0);
                    assert!(again.success && again.charge == Some(0));
                    assert_eq!(reader.committed(), size + 37);
                }
                Some(lane) => {
                    assert!(!written.success, "lane {lane}");
                    assert_eq!(code(written.error), Some(libc::ENOSPC), "lane {lane}");
                    assert_eq!(written.written.unwrap_or(0), 0);
                    assert!(written.attributes.is_none());
                    assert!(reader.failed() && spy.terminal() == 1);
                    assert_eq!(written.charge, Some(size + 37));
                    assert_eq!(reader.committed(), size + 37);
                    let again = reader.write(123, 19, &segments, 0);
                    assert!(!again.success);
                    assert_eq!(
                        again.error,
                        Some((libc::EBADF, Some("unknown remote write handle".to_owned())))
                    );
                    assert_eq!(writes(), u32::from(count), "no lane was asked again");
                }
            }
            reader.quiesce();
            family.control.assert_closed();
            for control in &family.lane_controls {
                control.assert_closed();
            }
        }
    }
    POLL_MILLISECONDS.store(20, Ordering::SeqCst);
}

/// A parallel write over two lanes, each sending one message or two, is
/// charged from the lanes' final answers: the growth the latest final's
/// allocation shows, even when an earlier final showed more; the reserved
/// growth when the latest final has no allocation to show; and the
/// reserved growth when a lane, either one, commits only part of its range,
/// which fails the write with that lane's errno (ENOSPC) and ends the
/// session. The primary's page counts a committed write once, whole, and a
/// failed one not at all.
pub(crate) fn parallel_write_accounting() {
    POLL_MILLISECONDS.store(60_000, Ordering::SeqCst);
    for messages in [1u64, 2] {
        for scenario in 0..5u64 {
            let lane_bytes = messages * PAYLOAD;
            let batch = 2 * lane_bytes;
            let reserved = 12288;
            let (directory, path) = scratch("page");
            let options = Options::rdma(true);
            let family = Family::with_page(options, 2, file(0), Some(&path));
            let reader = &family.primary;
            assert_eq!(reader.open(b"/file", true).handle, 123);
            let endpoints = family.endpoints();
            for (lane, endpoint) in endpoints.iter().enumerate() {
                let lane = lane as u64;
                endpoint.answer_writes(move |write, extents, sent, data| {
                    assert_eq!(
                        (extents, write.length),
                        (
                            &[protocol::WriteExtent {
                                offset: lane * lane_bytes,
                                length: lane_bytes,
                            }][..],
                            lane_bytes
                        )
                    );
                    assert_eq!(sent, 1 + messages, "the lane's range is one window");
                    assert!(data.iter().all(|byte| *byte == 0));
                    let refused = scenario == lane + 1;
                    // The second lane commits last: its final's generation
                    // is the higher.
                    let allocated = match (lane, scenario) {
                        (0, 3) => 16384,
                        (0, _) => 4096,
                        (_, 4) => 0,
                        (_, 3) => 4096,
                        _ => 8192,
                    };
                    let transferred = if refused { lane_bytes / 2 } else { lane_bytes };
                    let status = if refused { libc::ENOSPC } else { 0 };
                    last(write, status, transferred, batch, allocated, 1 + lane)
                });
            }
            let spy = install(Spy::new(options.connection));
            let first = [0u8; 13];
            let rest = vec![0u8; batch as usize - 13];
            let written = reader.write(123, 0, &[&first[..], &[], &rest[..]], reserved);
            for endpoint in &endpoints {
                assert_eq!(endpoint.writes(), (1, 1 + messages as u32));
            }
            let expected = match scenario {
                0 => 8192,
                3 => 4096,
                _ => reserved,
            };
            assert_eq!(written.charge, Some(expected), "scenario {scenario}");
            assert_eq!(reader.committed(), expected);
            let counted = page(&path).map(|(_, read, written)| (read, written));
            if matches!(scenario, 0 | 3 | 4) {
                assert!(written.success && written.error.is_none());
                assert_eq!(written.written, Some(batch as usize));
                assert!(!reader.failed() && spy.terminal() == 0);
                assert_eq!(counted, Some((0, batch)));
            } else {
                assert!(!written.success);
                assert_eq!(
                    code(written.error),
                    Some(libc::ENOSPC),
                    "scenario {scenario}"
                );
                assert_eq!(written.written.unwrap_or(0), 0);
                assert!(written.attributes.is_none());
                assert!(reader.failed() && spy.terminal() == 1);
                assert_eq!(counted, Some((0, 0)));
            }
            reader.quiesce();
            family.control.assert_closed();
            for control in &family.lane_controls {
                control.assert_closed();
            }
            remove_scratch(&directory);
        }
    }
    POLL_MILLISECONDS.store(20, Ordering::SeqCst);
}

/// A read across three of four lanes' stripes asks those three lanes, not
/// the fourth, and assembles their bytes in file order; the primary's page
/// counts the read once. After a drain resets the family's cache, a lane
/// whose read cannot be posted fails the read (EIO), which the page does
/// not count, and ends the session, which reports once.
pub(crate) fn stripe_assembly_and_failure() {
    POLL_MILLISECONDS.store(60_000, Ordering::SeqCst);
    let count = 4u8;
    let size = u64::from(count) * STRIPE + 13;
    let (directory, path) = scratch("page");
    let options = Options::rdma(false);
    let family = Family::with_page(options, count, file(size), Some(&path));
    let endpoints = family.endpoints();
    for (lane, endpoint) in endpoints.iter().enumerate() {
        endpoint.serve_pattern(count.into(), lane as u32);
    }
    let reader = &family.primary;
    assert_eq!(reader.open(b"/file", false).handle, 123);
    let length = 2 * STRIPE as usize + 37;
    let mut output = vec![0xa5u8; length + 16];
    reader
        .read_into(123, 0, &mut output[8..8 + length])
        .expect("the striped read");
    let mut expected = vec![0u8; length];
    pattern(123, 0, &mut expected);
    assert!(output[8..8 + length] == expected[..]);
    assert!(
        output[..8]
            .iter()
            .chain(&output[8 + length..])
            .all(|byte| *byte == 0xa5)
    );
    Family::settle(&family.members());
    let asked: Vec<bool> = endpoints.iter().map(|e| e.reads().0 > 0).collect();
    assert_eq!(asked, [true, true, true, false]);
    let counted = || page(&path).map(|(_, read, written)| (read, written));
    assert_eq!(counted(), Some((length as u64, 0)));
    let spy = install(Spy::new(options.connection));
    // A root lookup drains the family: the next read is a new arrival.
    assert!(reader.stat(b"").failure.is_none());
    endpoints[1].fail_post();
    let mut byte = [0xa5u8];
    let failed = reader.read_into(123, STRIPE, &mut byte).err();
    assert_eq!(code(failed), Some(libc::EIO));
    assert_eq!(byte, [0xa5]);
    assert!(reader.failed());
    assert_eq!((spy.terminal(), spy.credentials()), (1, 0));
    assert_eq!(counted(), Some((length as u64, 0)));
    reader.invalidate();
    family.control.assert_closed();
    for control in &family.lane_controls {
        control.assert_closed();
    }
    remove_scratch(&directory);
    POLL_MILLISECONDS.store(20, Ordering::SeqCst);
}

/// A family that loses one lane's link while another stays up fails as a
/// lost connection, with no terminal report, and asks for its resume at the
/// handover's pace (0.1 s), past the settle as well, since the Agent
/// downgrades the connection to the links still up at once. A family whose
/// lane fails with no link gone asks at that pace only while the link
/// watcher may still speak, one second, and at the ordinary pace (2 s)
/// after.
pub(crate) fn lost_lane_link_polls_at_the_handover_pace() {
    crate::iokit_hooks::interface(b"rdma_en8", 8);
    for link in [true, false] {
        let options = Options::rdma(false);
        let family = Family::new(options, 2, file(4 * STRIPE));
        let endpoints = family.endpoints();
        for (lane, endpoint) in endpoints.iter().enumerate() {
            endpoint.serve_pattern(2, lane as u32);
        }
        let reader = &family.primary;
        assert_eq!(reader.open(b"/file", false).handle, 123);
        let spy = install(Spy::new(options.connection));
        POLL_PACE.store(0, Ordering::SeqCst);
        if link {
            assert_eq!(crate::iokit_hooks::end(Some(8)), 0);
        } else {
            endpoints[1].fail_post();
        }
        // Lane one's stripe.
        let mut byte = [0xa5u8];
        let failed = reader.read_into(123, STRIPE, &mut byte).err();
        assert_eq!(code(failed), Some(libc::EIO));
        assert!(reader.failed());
        if link {
            assert_eq!(spy.terminal(), 0, "a lost link is no terminal end");
        }
        assert!(
            eventually(2.0, || poll_pace() == 100),
            "the handover's pace"
        );
        if link {
            // Past the settle: the lost link keeps the pace.
            std::thread::sleep(Duration::from_millis(1200));
            POLL_PACE.store(0, Ordering::SeqCst);
            assert!(
                eventually(1.0, || poll_pace() == 100),
                "the lost link's pace"
            );
        } else {
            assert!(eventually(3.0, || poll_pace() == 2000), "the ordinary pace");
        }
        reader.invalidate();
        family.control.assert_closed();
    }
}
