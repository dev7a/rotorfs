//! Writes across a read-lane family and the reads it stripes: a parallel
//! write's assembly on every lane at once with a lane's partial commit, on
//! the family's read lanes and on its write lanes, a write on a session's
//! write lane beside its read lane's reads, a parallel write's
//! accounting from the lanes' final answers, a striped read's assembly with
//! a lane whose READ the server refuses, and the resume poll's pace once
//! one of a family's links lost its peer. The bounds of a write's layout
//! are CoreRust/src/buffers_tests.rs's.
use crate::verbs::{Damage, Final, Write};
use crate::{
    agent::Route,
    big_endian::{put_u32, put_u64, u64_at},
    broker::{Spy, install},
    core::Options,
    hooks::{
        HORIZON, POLL_PACE, RESUME_QUEUE, hold_polls, hold_raw_clock, poll_pace, polls,
        release_raw_clock,
    },
    lifetime::Family,
    peer::{
        File, PAST_LANE_LOSS_SETTLE, advance_between_polls, eventually, page, rdma_session,
        remove_scratch, scratch,
    },
    tcp::pattern,
};
use rotorfs_core::{cell, protocol};
use std::{
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicU32, Ordering},
    },
    time::Instant,
};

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
    write: &Write,
    status: i32,
    transferred: u64,
    size: u64,
    allocated: u64,
    generation: u64,
) -> Final {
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
    Final {
        refused: false,
        response: answer,
    }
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
    /// with the attributes, as the share server does.
    fn answer(
        self: &Arc<Self>,
        lane: usize,
    ) -> impl FnMut(&Write, &[protocol::WriteExtent], u64, &[u8]) -> Final + Send + 'static {
        let group = Arc::clone(self);
        move |write, extents, sent, data| {
            // The table's cell, then the data's: one window per lane.
            assert_eq!(sent, 1 + cell::cells(write.length), "one window per lane");
            let mut state = group.state.lock().unwrap();
            state.1 += 1;
            group.changed.notify_all();
            let deadline = Instant::now() + HORIZON;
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
    let resume_polls = hold_polls();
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
    assert_eq!(polls(&reader.queue(RESUME_QUEUE)), (0, 0));
    family.assert_released();
    drop(resume_polls);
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
///
/// A family with a write lane beside each read lane splits the write over
/// its write lanes in the same way, on each link's write channel, and a
/// family with none over its read lanes.
pub(crate) fn parallel_write_assembly() {
    let resume_polls = hold_polls();
    for (count, writers) in (2..=4u8).flat_map(|count| [(count, false), (count, true)]) {
        for failing in std::iter::once(None).chain((0..count as usize).map(Some)) {
            let size = u64::from(count) * PAYLOAD + 137;
            let source: Vec<u8> = (0..size)
                .map(|index| (index * 37 + index / 251) as u8)
                .collect();
            let options = Options::rdma(true);
            let mut family = Family::new(options, count, file(0));
            if writers {
                family.admit_writers(options);
            }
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
            // Every WRITE travelled on a write lane's channel, or none did.
            let on_writers: u32 = endpoints.iter().map(|e| e.writer_writes()).sum();
            assert_eq!(on_writers, if writers { writes() } else { 0 });
            reader.quiesce();
            let failed = usize::from(failing.is_some());
            assert_eq!(
                polls(&reader.queue(RESUME_QUEUE)),
                (failed, 0),
                "{count} lanes, failing {failing:?}"
            );
            family.assert_released();
        }
    }
    drop(resume_polls);
}

/// A session with a write lane sends its writes on it. The WRITE and its
/// cells travel on the write lane's channel, so the read lane keeps what it
/// holds of another file: a read of those bytes after the write asks the
/// server nothing. The written file's own bytes go before its write, and
/// its next read asks again. A write the server refuses keeps the session,
/// as it does on a lane that reads too, and the next write goes on.
///
/// A write does not wait for the read lane either: it is sent and answered
/// while a READ the read lane's stream asked is open, its answer held. Nor
/// does the read lane wait for a write: while a write's last answer is kept
/// back, a read on the primary's own lane is asked and answered.
pub(crate) fn a_write_lane_carries_writes_beside_the_read_lane() {
    const MIB: u64 = 1 << 20;
    let resume_polls = hold_polls();
    let files = |size| {
        vec![
            File {
                path: b"/file",
                handle: 123,
                size,
            },
            File {
                path: b"/other",
                handle: 124,
                size,
            },
        ]
    };
    // The server commits every write but the `refused`th, from 1.
    let serve = |family: &Family, size: u64, refused: u32| {
        let taken = Arc::new(AtomicU32::new(0));
        family.endpoints()[0].answer_writes(move |write, extents, sent, data| {
            let length = write.length;
            assert_eq!(extents, &[protocol::WriteExtent { offset: 7, length }][..]);
            assert_eq!(sent, 1 + cell::cells(length));
            assert!(data.iter().all(|byte| *byte == write.handle as u8));
            let ordinal = taken.fetch_add(1, Ordering::SeqCst) + 1;
            if ordinal == refused {
                // A refusal names its request and nothing of the file.
                let mut response = [0u8; size_of::<protocol::TLShareResponseWire>()];
                put_u32(&mut response, 0, protocol::TLShareResponseMagic as u32);
                put_u32(&mut response, 4, protocol::TLShareProtocolVersion as u32);
                put_u32(&mut response, 8, libc::EACCES as u32);
                put_u64(&mut response, 16, write.request);
                return Final {
                    refused: true,
                    response,
                };
            }
            last(write, 0, length, size, size, u64::from(ordinal) + 1)
        });
    };
    let options = Options::rdma(true);

    // What the read lane keeps, and what it lets go.
    let (offset, length) = (53, 3 * MIB + 41);
    let size = offset + length + MIB;
    let mut family = Family::of(rdma_session(options, files(size)));
    family.admit_writers(options);
    let (reader, endpoint) = (&family.primary, family.endpoints()[0]);
    serve(&family, size, 3);
    let spy = install(Spy::new(options.connection));
    assert_eq!(reader.open(b"/file", true).handle, 123);
    assert_eq!(reader.open(b"/other", true).handle, 124);
    let read = |length: u64| {
        let bytes = reader.read(123, offset + 7, length as usize);
        assert!(bytes.expect("a read of the file").iter().all(|b| *b == 0));
        family.settle();
        endpoint.reads().0
    };
    reader
        .read(123, offset, length as usize)
        .expect("a read of the file");
    assert_eq!(read(length - 7), 1, "the cache serves the read again");
    // More than a window of data cells: the write's ACK and its FINAL come
    // on the write lane's channel too.
    let other = vec![124u8; 13 * MIB as usize + 5];
    let written = reader.write(124, 7, &[&other[..5], &other[5..]], 4096);
    assert!(written.success && written.error.is_none());
    assert_eq!(written.written, Some(other.len()));
    let attributes = written.attributes.expect("the write's attributes");
    assert_eq!(u64_at(&attributes, 48), size);
    assert_eq!((endpoint.writes().0, endpoint.writer_writes()), (1, 1));
    assert_eq!(read(length - 7), 1, "the read lane kept the other file");
    let own = vec![123u8; 2 * MIB as usize];
    let written = reader.write(123, 7, &[&own], 4096);
    assert!(written.success && written.written == Some(own.len()));
    assert_eq!(read(MIB), 2, "the written file's bytes went with its write");
    let refused = reader.write(124, 7, &[&other[..MIB as usize]], 4096);
    assert!(!refused.success);
    assert_eq!(code(refused.error), Some(libc::EACCES));
    assert!(!reader.failed() && spy.terminal() == 0);
    let again = reader.write(124, 7, &[&other[..MIB as usize]], 4096);
    assert!(again.success && again.written == Some(MIB as usize));
    assert_eq!((endpoint.writes().0, endpoint.writer_writes()), (4, 4));
    assert_eq!(read(MIB), 2, "a refused write and the next one end no read");
    assert_eq!((spy.credentials(), spy.terminal()), (0, 0));
    reader.quiesce();
    assert_eq!(polls(&reader.queue(RESUME_QUEUE)), (0, 0));
    family.assert_released();

    // A READ open beside the write. Dense forward reads establish
    // read-ahead; the stream's next READ is then held unanswered.
    let size = 256 * MIB;
    let mut family = Family::of(rdma_session(options, files(size)));
    family.admit_writers(options);
    let (reader, endpoint) = (&family.primary, family.endpoints()[0]);
    serve(&family, size, 0);
    let spy = install(Spy::new(options.connection));
    assert_eq!(reader.open(b"/file", true).handle, 123);
    assert_eq!(reader.open(b"/other", true).handle, 124);
    family.read_forward(0, 65 * MIB);
    family.settle();
    let hold = endpoint.keep_read();
    family.read_forward(65 * MIB, 66 * MIB);
    assert!(hold.entered.wait(), "the stream asked its next READ");
    let written = reader.write(124, 7, &[&other], 4096);
    assert!(written.success && written.written == Some(other.len()));
    assert_eq!((endpoint.writes().0, endpoint.writer_writes()), (1, 1));
    assert!(endpoint.awaiting_ack(), "the READ is still open");
    hold.release.signal();
    family.read_forward(66 * MIB, 68 * MIB);
    family.settle();
    assert!(!reader.failed());

    // A read beside an open write: the write holds the primary's monitor
    // for its checks and its accounting, and not while its cells travel.
    let hold = endpoint.keep_write();
    let reads = endpoint.reads().0;
    std::thread::scope(|scope| {
        let writing = scope.spawn(|| reader.write(124, 7, &[&other], 4096));
        assert!(hold.entered.wait(), "the write's cells are in");
        let bytes = reader.read(123, 200 * MIB, MIB as usize);
        assert!(
            bytes
                .expect("a read beside the write")
                .iter()
                .all(|b| *b == 0)
        );
        assert!(endpoint.reads().0 > reads, "the read asked the server");
        assert!(!writing.is_finished(), "the write is still open");
        hold.release.signal();
        // The link's thread polls again for the next read.
        let bytes = reader.read(123, 220 * MIB, MIB as usize);
        assert!(
            bytes
                .expect("a read after the write")
                .iter()
                .all(|b| *b == 0)
        );
        let written = writing.join().unwrap();
        assert!(written.success && written.written == Some(other.len()));
    });
    assert_eq!((endpoint.writes().0, endpoint.writer_writes()), (2, 2));
    family.settle();
    assert!(!reader.failed());
    assert_eq!((spy.credentials(), spy.terminal()), (0, 0));
    reader.quiesce();
    assert_eq!(polls(&reader.queue(RESUME_QUEUE)), (0, 0));
    family.assert_released();
    drop(resume_polls);
}

/// A write lane whose control ends while the server owes a write's last
/// answer fails the write and the session as a lost connection, with no
/// terminal report, though the primary's own control is up: the primary
/// asks each lane of the family whether it lost its transport before it
/// reports (`Session::terminal_locked`). The primary's cleanup then takes
/// the write lane with the rest of the family.
pub(crate) fn a_write_lane_that_lost_its_control_ends_the_session_as_a_loss() {
    let options = Options::rdma(true);
    let size = 64 << 20;
    let mut family = Family::of(rdma_session(options, file(size)));
    family.admit_writers(options);
    let (reader, endpoint) = (&family.primary, family.endpoints()[0]);
    endpoint.answer_writes(move |write, _, _, _| last(write, 0, write.length, size, size, 2));
    let spy = install(Spy::new(options.connection));
    assert_eq!(reader.open(b"/file", true).handle, 123);
    let hold = endpoint.keep_write();
    let data = vec![123u8; 1 << 20];
    let written = std::thread::scope(|scope| {
        let writing = scope.spawn(|| reader.write(123, 7, &[&data], 4096));
        assert!(hold.entered.wait(), "the write's cells are in");
        family.writer_peers[0]
            .shutdown(std::net::Shutdown::Both)
            .expect("the write lane's control ends");
        let ended = eventually(|| writing.is_finished());
        hold.release.signal();
        assert!(ended, "the write ends with its lane's control");
        writing.join().unwrap()
    });
    assert!(!written.success && written.written.unwrap_or(0) == 0);
    assert_eq!(code(written.error), Some(libc::EIO));
    assert_eq!((endpoint.writes().0, endpoint.writer_writes()), (1, 1));
    assert!(reader.failed());
    assert_eq!(spy.terminal(), 0, "a lost control is no terminal end");
    reader.quiesce();
    family.assert_released();
}

/// A parallel write over two lanes, each sending 1 MiB or 2 MiB, is
/// charged from the lanes' final answers: the growth the latest final's
/// allocation shows, even when an earlier final showed more; the reserved
/// growth when the latest final has no allocation to show; and the
/// reserved growth when a lane, either one, commits only part of its range,
/// which fails the write with that lane's errno (ENOSPC) and ends the
/// session. The primary's page counts a committed write once, whole, and a
/// failed one not at all.
pub(crate) fn parallel_write_accounting() {
    let resume_polls = hold_polls();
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
                    assert_eq!(
                        sent,
                        1 + cell::cells(lane_bytes),
                        "the lane's range is one window"
                    );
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
                // The lane's table and its data's cells.
                assert_eq!(endpoint.writes(), (1, 1 + cell::cells(lane_bytes) as u32));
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
            let failed = usize::from(matches!(scenario, 1 | 2));
            assert_eq!(
                polls(&reader.queue(RESUME_QUEUE)),
                (failed, 0),
                "scenario {scenario}"
            );
            family.assert_released();
            remove_scratch(&directory);
        }
    }
    drop(resume_polls);
}

/// A read across three of four lanes' stripes asks those three lanes, not
/// the fourth, and assembles their bytes in file order; the primary's page
/// counts the read once. After a drain resets the family's cache, a lane
/// whose READ the server refuses fails the read with the server's errno
/// (EIO), which the page does not count, and ends the session, which
/// reports once.
pub(crate) fn stripe_assembly_and_failure() {
    let resume_polls = hold_polls();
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
    family.settle();
    let asked: Vec<bool> = endpoints.iter().map(|e| e.reads().0 > 0).collect();
    assert_eq!(asked, [true, true, true, false]);
    let counted = || page(&path).map(|(_, read, written)| (read, written));
    assert_eq!(counted(), Some((length as u64, 0)));
    let spy = install(Spy::new(options.connection));
    // A root lookup drains the family: the next read is a new arrival.
    assert!(reader.stat(b"").failure.is_none());
    endpoints[1].refuse_next(libc::EIO as u32, Damage::None);
    let mut byte = [0xa5u8];
    let failed = reader.read_into(123, STRIPE, &mut byte).err();
    assert_eq!(code(failed), Some(libc::EIO));
    assert_eq!(byte, [0xa5]);
    assert!(reader.failed());
    assert_eq!((spy.terminal(), spy.credentials()), (1, 0));
    assert_eq!(counted(), Some((length as u64, 0)));
    reader.invalidate();
    assert_eq!(
        polls(&reader.queue(RESUME_QUEUE)),
        (1, 0),
        "the failure's resume poll is held"
    );
    family.assert_released();
    remove_scratch(&directory);
    drop(resume_polls);
}

/// A family that loses one lane's link while another stays up fails as a
/// lost connection, with no terminal report, and asks for its resume at the
/// handover's pace (0.1 s), past the settle as well, since the Agent
/// downgrades the connection to the links still up at once. The link is
/// the Agent's, and the lane learns from its region that it is gone: the
/// read of the lane's stripe that starts after the loss meets it at its
/// OPEN and answers EIO, as a read that was open at the loss does, whatever
/// errno the link retired with. Which link's peer went is the link
/// watcher's to say, by IOKit's report that the peer interface of the
/// lane's device ended, and the session reads the watcher's note whenever
/// it comes within the settle. The case holds the raw clock from before the
/// loss, so the session's failure is within the settle until the case moves
/// the clock past it.
///
/// In the first pass the report comes first: the watcher fences the Agent's
/// link, which retires with ENOTCONN. In the second the lane fails first,
/// as it does when the Agent's link sees the error the driver marks on its
/// queue pair before IOKit speaks: the link's polls fail, it retires with
/// EIO, the read fails and the session with it, and the report comes only
/// then. A family whose lane fails with no link gone keeps the handover's
/// pace only for the settle
/// (attach::attached_stripe_uses_a_link_for_each_lane).
///
/// This process is the Agent too, whose links start the one watcher a
/// process has. That the extension's own process starts one, with no link
/// in it, is handshake::lane_handshake_starts_the_link_watcher.
pub(crate) fn lost_lane_link_polls_at_the_handover_pace() {
    crate::iokit_hooks::interface(b"rdma_en8", 8);
    for report_first in [true, false] {
        let options = Options::rdma(false);
        let family = Family::new(options, 2, file(4 * STRIPE));
        let endpoints = family.endpoints();
        for (lane, endpoint) in endpoints.iter().enumerate() {
            endpoint.serve_pattern(2, lane as u32);
        }
        let reader = &family.primary;
        assert_eq!(reader.open(b"/file", false).handle, 123);
        let spy = install(Spy::new(options.connection));
        hold_raw_clock();
        POLL_PACE.store(0, Ordering::SeqCst);
        if report_first {
            // The second lane's device, rdma_en8, loses its peer.
            assert_eq!(crate::iokit_hooks::end(Some(8)), 0);
        } else {
            endpoints[1].fail_polls();
        }
        assert!(
            eventually(|| !family.peer.linked(&Route::lane(1))),
            "the Agent retired the lane's link"
        );
        assert!(
            family.peer.linked(&Route::lane(0)),
            "the primary's link is up"
        );
        // Lane one's stripe.
        let mut byte = [0xa5u8];
        let failed = reader.read_into(123, STRIPE, &mut byte).err();
        assert_eq!(code(failed), Some(libc::EIO), "{report_first}");
        assert_eq!(byte, [0xa5]);
        assert!(reader.failed());
        assert_eq!(spy.terminal(), 0, "a lost link is no terminal end");
        assert!(eventually(|| poll_pace() == 100), "the handover's pace");
        if !report_first {
            // The session failed, and IOKit's report follows it.
            assert_eq!(crate::iokit_hooks::end(Some(8)), 0);
        }
        // Past the settle: the lost link keeps the pace.
        advance_between_polls(&reader.queue(RESUME_QUEUE), PAST_LANE_LOSS_SETTLE);
        assert!(eventually(|| poll_pace() == 100), "the lost link's pace");
        release_raw_clock();
        assert_eq!(spy.terminal(), 0);
        reader.quiesce();
        family.assert_released();
    }
}

/// A lane that lost its link while it sat idle still counts as a lost
/// transport when the primary then fails for a fault of the server's. The
/// idle lane's region reads lost, but nothing asks that lane, so its fence
/// has no lost mark of its own until the session looks (`transport_lost`).
/// The session looks at every lane of the family before it decides whether
/// the failure is terminal: the volume resumes, as it does for any loss of a
/// link, and no terminal report reaches the broker. The primary's read
/// answers EIO, as the fault's own errno.
pub(crate) fn an_idle_lane_that_lost_its_link_keeps_a_server_fault_from_ending_the_volume() {
    crate::iokit_hooks::interface(b"rdma_en8", 8);
    let options = Options::rdma(false);
    let family = Family::new(options, 2, file(4 * STRIPE));
    let endpoints = family.endpoints();
    for (lane, endpoint) in endpoints.iter().enumerate() {
        endpoint.serve_pattern(2, lane as u32);
    }
    let reader = &family.primary;
    assert_eq!(reader.open(b"/file", false).handle, 123);
    let spy = install(Spy::new(options.connection));
    // The second lane's device loses its peer, and no read goes to that lane.
    assert_eq!(crate::iokit_hooks::end(Some(8)), 0);
    assert!(
        eventually(|| !family.peer.linked(&Route::lane(1))),
        "the Agent retired the lane's link"
    );
    assert!(
        family.peer.linked(&Route::lane(0)),
        "the primary's link is up"
    );
    // The primary's first cell lands damaged in every pass: a fault of the
    // server's, with the primary's link up.
    endpoints[0].corrupt(1, 0, protocol::TLShareMaximumRetries as u32 + 1);
    let mut output = [0xa5u8; 32];
    let failed = reader.read_into(123, 0, &mut output).err();
    assert_eq!(code(failed), Some(libc::EIO));
    assert!(output.iter().all(|byte| *byte == 0xa5));
    assert!(reader.failed());
    assert_eq!(
        spy.terminal(),
        0,
        "a lost link elsewhere is no terminal end"
    );
    reader.quiesce();
    family.assert_released();
}
