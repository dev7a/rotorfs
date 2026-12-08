//! The write on the port, against a scripted Agent on the other mapping of
//! the lane's region (port_rig.rs). The test's thread runs the write; the
//! Agent's thread takes the cells the write feeds, copies their payloads
//! out as the Agent does, and answers with a retry or the write's end.
use super::*;
use crate::cells::port_rig::{self, DOORBELLS, FEED, LOST, PAYLOAD, Rig, Taker, WRITER, play};
use std::sync::{Mutex, atomic::Ordering};

/// A slab with room for a write's window and more.
const SLOTS: u16 = 160;
const ID: u64 = 71;
const HANDLE: u64 = 91;
const OFFSET: u64 = 177;
const RESPONSE: usize = size_of::<protocol::TLShareResponseWire>();
const EXTENT: usize = size_of::<protocol::TLShareWriteExtentWire>();

/// One write a case makes: its ranges, its data and the segments that lend
/// the data.
struct Job {
    extents: Vec<WriteExtent>,
    source: Vec<u8>,
    segments: Vec<Segment>,
}
impl Job {
    /// A write of `length` bytes into one range at OFFSET.
    fn new(length: usize) -> Self {
        let extents = if length == 0 {
            Vec::new()
        } else {
            vec![WriteExtent {
                offset: OFFSET,
                length: length as u64,
            }]
        };
        Self::ranges(extents)
    }
    /// A write that fills `extents`, lent in 75 segments, every other one
    /// empty and the rest of made-up lengths.
    fn ranges(extents: Vec<WriteExtent>) -> Self {
        let length = extents.iter().map(|extent| extent.length).sum::<u64>() as usize;
        let source = port_rig::pattern(5, 0, length);
        let mut segments: Vec<Segment> = (0..75)
            .map(|_| Segment {
                bytes: ptr::null(),
                length: 0,
            })
            .collect();
        let (mut done, mut random) = (0, 4242u32);
        for i in 0..37 {
            random = random.wrapping_mul(1664525).wrapping_add(1013904223);
            let left = length - done;
            let count = if i == 36 {
                left
            } else if left > 0 {
                random as usize % (left / 2 + 1)
            } else {
                0
            };
            segments[i * 2 + 1] = Segment {
                // SAFETY: within the source, or one past its end.
                bytes: unsafe { source.as_ptr().add(done) },
                length: count,
            };
            done += count;
        }
        Self {
            extents,
            source,
            segments,
        }
    }
    /// The write's cells: its table and its data.
    fn cells(&self) -> u64 {
        1 + cell::cells(self.source.len() as u64)
    }
    fn write(&self, io: &Io, id: u64) -> ClientResult {
        // SAFETY: the job keeps its source unchanged.
        unsafe {
            write(
                io,
                id,
                HANDLE,
                &self.extents,
                &self.segments,
                self.source.len(),
            )
        }
    }
    /// What the Agent took is the write: cell 0 its table, in the caller's
    /// order, and the data from cell 1, a full payload each and the last
    /// one the rest.
    fn took(&self, taker: &Taker) {
        let request = cell::Request {
            operation: protocol::TLShareCellOperationWrite,
            count: self.extents.len() as u32,
            handle: HANDLE,
            length: self.source.len() as u64,
            ..Default::default()
        };
        assert_eq!(taker.request, request);
        let mut table = vec![0; self.extents.len() * EXTENT];
        protocol::encode_write_extents(&self.extents, &mut table);
        assert_eq!(taker.cells[0], table);
        let data = &taker.cells[1..];
        assert!(data.iter().rev().skip(1).all(|cell| cell.len() == PAYLOAD));
        assert!(data.concat() == self.source);
    }
}
/// A length of `cells` full data cells and `rest` bytes more.
fn data(cells: usize, rest: usize) -> usize {
    cells * PAYLOAD + rest
}
/// The response record of the FINAL of write `id`.
fn response(id: u64, status: c_int, handle: u64, transferred: u64) -> [u8; RESPONSE] {
    let mut response = [0; RESPONSE];
    let magic = protocol::TLShareResponseMagic as u32;
    response[0..4].copy_from_slice(&magic.to_be_bytes());
    let version = protocol::TLShareProtocolVersion as u32;
    response[4..8].copy_from_slice(&version.to_be_bytes());
    response[8..12].copy_from_slice(&(status as u32).to_be_bytes());
    response[16..24].copy_from_slice(&id.to_be_bytes());
    response[24..32].copy_from_slice(&handle.to_be_bytes());
    response[32..40].copy_from_slice(&9_u64.to_be_bytes());
    response[40..48].copy_from_slice(&transferred.to_be_bytes());
    response
}
fn passed(r: &ClientResult) -> bool {
    r.error == 0 && !r.terminal && !r.has_partial && !r.refused_before_data
}
/// A protocol error: the write's commit is unknown.
fn broken(r: &ClientResult) -> bool {
    r.error == libc::EPROTO && r.terminal && !r.has_partial && !r.refused_before_data
}
/// Writes `job` as request ID against an Agent that takes every cell and
/// ends the write with `status` and `record`: the write's result, and what
/// the Agent took.
fn whole(
    rig: &Rig,
    job: &Job,
    status: c_int,
    record: Option<[u8; RESPONSE]>,
) -> (ClientResult, Taker) {
    let cells = job.cells();
    let took = Mutex::new(None);
    let result = rig.lend(|io| {
        play(
            || {
                let mut taker = rig.admit_write(ID);
                rig.take(&mut taker, cells);
                rig.agent
                    .finish(WRITER, status as u32, false, record.as_ref());
                *took.lock().unwrap() = Some(taker);
            },
            || job.write(io, ID),
        )
    });
    (result, took.into_inner().unwrap().unwrap())
}

/// A write is one OPEN, then its cells: cell 0 the table and the data from
/// cell 1, each payload where the write puts it. The write ends with its
/// FINAL, whose response the caller gets, with every slot back in the pool
/// and its seat free. A write of no bytes opens nothing.
#[test]
fn a_write_feeds_its_table_and_its_data() {
    for length in [1, 1000, PAYLOAD, PAYLOAD + 1, data(7, 123)] {
        let rig = Rig::new(SLOTS);
        let job = Job::new(length);
        let record = response(ID, 0, HANDLE, length as u64);
        let (result, taker) = whole(&rig, &job, 0, Some(record));
        assert!(passed(&result), "{length}: {}", result.error);
        assert!(result.response == record);
        job.took(&taker);
        assert_eq!(taker.cells.len() as u64, 1 + cell::cells(length as u64));
        assert!(taker.times.iter().all(|&times| times == 1));
        assert_eq!(port_rig::rung(), [DOORBELLS + 1]);
        assert_eq!((rig.out(), rig.agent.pop()), (0, Ok(None)));
        assert_eq!(rig.port.ended(), 0);
    }
    let rig = Rig::new(SLOTS);
    let result = rig.lend(|io| Job::new(0).write(io, ID));
    assert!(passed(&result));
    assert_eq!((port_rig::rung().len(), rig.agent.pop()), (0, Ok(None)));
}

/// A write of several hundred cells runs a window of cells ahead of the
/// Agent and no further: the feed of the cell past it waits until the Agent
/// took one, and each cell the Agent took gives its slot back.
#[test]
fn a_long_write_stays_within_the_feed_window() {
    let rig = Rig::new(SLOTS);
    let job = Job::new(data(300, 777));
    let cells = job.cells();
    assert_eq!(cells, 302);
    let record = response(ID, 0, HANDLE, job.source.len() as u64);
    let took = Mutex::new(None);
    let result = rig.lend(|io| {
        play(
            || {
                let mut taker = rig.admit_write(ID);
                // The write fed a window of cells and waits with the next
                // one in hand: the Agent took none.
                rig.asleep(WRITER);
                assert_eq!(rig.out(), FEED as usize + 1);
                rig.take(&mut taker, cells);
                rig.agent.finish(WRITER, 0, false, Some(&record));
                *took.lock().unwrap() = Some(taker);
            },
            || job.write(io, ID),
        )
    });
    assert!(passed(&result), "{}", result.error);
    assert!(result.response == record);
    let taker = took.into_inner().unwrap().unwrap();
    job.took(&taker);
    assert!(taker.times.iter().all(|&times| times == 1));
    assert_eq!((rig.out(), rig.agent.pop()), (0, Ok(None)));
}

/// A table of several ranges goes as cell 0, in the caller's order, and
/// the data of the ranges follows back to back, whatever the ranges'
/// boundaries.
#[test]
fn a_table_of_several_ranges_goes_as_cell_zero() {
    let rig = Rig::new(SLOTS);
    let extents = vec![
        WriteExtent {
            offset: 5 << 30,
            length: data(2, 5) as u64,
        },
        WriteExtent {
            offset: OFFSET,
            length: 10,
        },
        WriteExtent {
            offset: 1 << 30,
            length: data(1, PAYLOAD - 15) as u64,
        },
    ];
    let job = Job::ranges(extents);
    let record = response(ID, 0, HANDLE, job.source.len() as u64);
    let (result, taker) = whole(&rig, &job, 0, Some(record));
    assert!(passed(&result), "{}", result.error);
    job.took(&taker);
    assert_eq!(taker.cells[0].len(), 3 * EXTENT);
    assert_eq!(taker.cells.len(), 5);
    assert_eq!(rig.out(), 0);
}

/// A retry names the first cell to send again: every slot the port held is
/// back, and the write prepares the cells again from there, from its
/// caller's segments, while it still feeds or once it fed its last cell.
#[test]
fn a_retry_is_prepared_again_from_its_cell() {
    let rig = Rig::new(SLOTS);
    let job = Job::new(data(300, 777));
    let cells = job.cells();
    let record = response(ID, 0, HANDLE, job.source.len() as u64);
    let took = Mutex::new(None);
    let result = rig.lend(|io| {
        play(
            || {
                let mut taker = rig.admit_write(ID);
                // The server found the window of cell 150 bad while the
                // write fed the cells past cell 200.
                rig.take(&mut taker, 200);
                rig.rewind(&mut taker, 150);
                rig.take(&mut taker, cells);
                // It found the last window bad once the write fed its last
                // cell.
                rig.rewind(&mut taker, 290);
                rig.take(&mut taker, cells);
                rig.agent.finish(WRITER, 0, false, Some(&record));
                *took.lock().unwrap() = Some(taker);
            },
            || job.write(io, ID),
        )
    });
    assert!(passed(&result), "{}", result.error);
    let taker = took.into_inner().unwrap().unwrap();
    job.took(&taker);
    for (sequence, &times) in taker.times.iter().enumerate() {
        let again = (150..200).contains(&sequence) || sequence >= 290;
        assert_eq!(times, 1 + u32::from(again), "cell {sequence}");
    }
    assert_eq!((rig.out(), rig.agent.pop()), (0, Ok(None)));
}

/// A refused write ends at its FINAL, which answers the request with or
/// without a response record: the request failed, every slot is back and
/// the port goes on.
#[test]
fn a_refused_write_is_the_requests_alone() {
    let rig = Rig::new(SLOTS);
    // The write's cells and its OPEN leave the ring a place for the next
    // OPEN, whatever the Agent dropped by then.
    let job = Job::new(data(20, 9));
    for (id, recorded) in (ID..).zip([false, true]) {
        let record = recorded.then(|| response(id, libc::EROFS, 0, 0));
        let result = rig.lend(|io| {
            play(
                || {
                    rig.admit_write(id);
                    rig.agent
                        .finish(WRITER, libc::EROFS as u32, true, record.as_ref());
                },
                || job.write(io, id),
            )
        });
        assert_eq!(result.error, libc::EROFS);
        assert!(result.refused_before_data && !result.terminal && !result.has_partial);
        assert_eq!((rig.out(), rig.port.ended()), (0, 0));
    }
    // The lane's next write takes the seat.
    let next = ID + 2;
    let record = response(next, 0, HANDLE, job.source.len() as u64);
    let cells = job.cells();
    let result = rig.lend(|io| {
        play(
            || {
                let mut taker = rig.admit_write(next);
                rig.take(&mut taker, cells);
                rig.agent.finish(WRITER, 0, false, Some(&record));
            },
            || job.write(io, next),
        )
    });
    assert!(passed(&result), "{}", result.error);
    assert_eq!(rig.out(), 0);

    // A refusal that names a handle or bytes, or has no errno, is no
    // refusal.
    for (id, status, handle, transferred) in [
        (next + 1, libc::EROFS, HANDLE, 0),
        (next + 2, libc::EROFS, 0, 1),
        (next + 3, 0, 0, 0),
    ] {
        let record = response(id, status, handle, transferred);
        let result = rig.lend(|io| {
            play(
                || {
                    rig.admit_write(id);
                    rig.agent.finish(WRITER, status as u32, true, Some(&record));
                },
                || job.write(io, id),
            )
        });
        assert!(broken(&result), "{id}: {}", result.error);
    }
}

/// A file error in the FINAL is the request's: the write reports the
/// response's partial progress and the port goes on. EBADMSG and EPROTO
/// leave the commit unknown.
#[test]
fn a_file_error_in_the_final_reports_partial_progress() {
    let length = data(20, 1);
    for (status, terminal) in [
        (libc::ENOSPC, false),
        (libc::EIO, false),
        (libc::EBADMSG, true),
        (libc::EPROTO, true),
    ] {
        let rig = Rig::new(SLOTS);
        let job = Job::new(length);
        let record = response(ID, status, HANDLE, data(3, 0) as u64);
        let (result, taker) = whole(&rig, &job, status, Some(record));
        assert_eq!((result.error, result.terminal), (status, terminal));
        assert!(result.has_partial && !result.refused_before_data);
        assert!(result.response == record);
        job.took(&taker);
        assert_eq!((rig.out(), rig.port.ended()), (0, 0));
    }
}

/// A FINAL before the write's last cell ends it early: the write feeds no
/// more and takes the FINAL's result, with the cells the Agent never took
/// back in the pool. One that claims the whole write is a protocol error.
#[test]
fn an_early_final_stops_the_write() {
    for (status, transferred) in [(libc::EDQUOT, data(5, 0)), (0, data(300, 777))] {
        let rig = Rig::new(SLOTS);
        let job = Job::new(data(300, 777));
        let record = response(ID, status, HANDLE, transferred as u64);
        let result = rig.lend(|io| {
            play(
                || {
                    let mut taker = rig.admit_write(ID);
                    rig.take(&mut taker, 10);
                    rig.agent
                        .finish(WRITER, status as u32, false, Some(&record));
                },
                || job.write(io, ID),
            )
        });
        if status == 0 {
            assert!(broken(&result), "{}", result.error);
        } else {
            assert_eq!((result.error, result.terminal), (status, false));
            assert!(result.has_partial && result.response == record);
        }
        assert_eq!((rig.out(), rig.port.ended()), (0, 0));
    }
}

/// A FINAL that is not the write's is a protocol error: a response record
/// of another request, with another status or another handle, a count of
/// bytes that is not the write's, more bytes than the write has, and no
/// record at all.
#[test]
fn a_final_that_is_not_the_writes_is_a_protocol_error() {
    let length = data(2, 2) as u64;
    let records = [
        (0, Some(response(ID + 1, 0, HANDLE, length))),
        (0, Some(response(ID, libc::EIO, HANDLE, length))),
        (0, Some(response(ID, 0, HANDLE + 1, length))),
        (0, Some(response(ID, 0, HANDLE, length - 1))),
        (libc::EIO, Some(response(ID, libc::EIO, HANDLE, length + 1))),
        (0, None),
        (libc::EIO, None),
    ];
    for (index, (status, record)) in records.into_iter().enumerate() {
        let rig = Rig::new(SLOTS);
        let job = Job::new(length as usize);
        let (result, _) = whole(&rig, &job, status, record);
        assert!(broken(&result), "{index}: {}", result.error);
        assert_eq!(rig.out(), 0);
    }
}

/// A write whose wait passes its deadline fails with EIO, with its commit
/// unknown: the port gave the write up, its seat is free and every slot is
/// back in the pool, whether the write waited to feed or for its end. The
/// port goes on to the next write.
#[test]
fn a_write_given_up_at_its_deadline_is_eio_with_its_slots_back() {
    for length in [data(300, 0), data(3, 0)] {
        let rig = Rig::new(SLOTS);
        let job = Job::new(length);
        let _clock = port_rig::freeze(500.);
        let result = rig.lend(|io| {
            play(
                || {
                    rig.admit_write(ID);
                    // The Agent takes no cell and sends no answer.
                    rig.give_up(WRITER, ID);
                },
                || job.write(io, ID),
            )
        });
        assert_eq!((result.error, result.terminal), (libc::EIO, true));
        assert!(!result.has_partial && !result.refused_before_data);
        assert_eq!((rig.port.ended(), rig.out()), (0, 0));
        assert_eq!(rig.agent.pop(), Ok(None));

        let next = Job::new(data(2, 5));
        let record = response(ID + 1, 0, HANDLE, next.source.len() as u64);
        let cells = next.cells();
        let result = rig.lend(|io| {
            play(
                || {
                    let mut taker = rig.admit_write(ID + 1);
                    rig.take(&mut taker, cells);
                    rig.agent.finish(WRITER, 0, false, Some(&record));
                },
                || next.write(io, ID + 1),
            )
        });
        assert!(passed(&result), "{length}: {}", result.error);
        assert_eq!((rig.port.ended(), rig.out()), (0, 0));
    }
}

/// A region the Agent lost, and a reader that stopped, end a write that
/// waits, with the port's error and the commit unknown: EIO for a lost
/// lane, whatever errno the Agent stored for the link. The port ended, and
/// the slots it held stay out of the pool, which goes with the region.
#[test]
fn a_lost_region_and_a_stop_end_a_write() {
    for (stop, ended) in [(false, libc::EIO), (true, libc::ECANCELED)] {
        // The write waits to feed, or for its end.
        for length in [data(300, 0), data(3, 0)] {
            let rig = Rig::new(SLOTS);
            let job = Job::new(length);
            let held = (job.cells() as usize).min(FEED as usize + 1);
            let result = rig.lend(|io| {
                play(
                    || {
                        rig.admit_write(ID);
                        rig.asleep(WRITER);
                        if stop {
                            rig.dead.store(libc::ECANCELED, Ordering::Relaxed);
                        } else {
                            rig.agent.set_state(LOST, libc::ENETDOWN as u32);
                        }
                    },
                    || job.write(io, ID),
                )
            });
            assert_eq!((result.error, result.terminal), (ended, true), "{stop}");
            assert!(!result.has_partial && !result.refused_before_data);
            assert_eq!(rig.port.ended(), ended);
            assert_eq!(rig.out(), held, "a port that ended keeps the slots");
            // Nothing opens on a port that ended.
            let next = rig.lend(|io| job.write(io, ID + 1));
            assert_eq!((next.error, next.terminal), (ended, true));
            assert_eq!(rig.out(), held);
        }
    }
}

/// A write whose ranges, segments or pool are not a write's is EINVAL,
/// which is the request's alone: nothing is opened. A write whose doorbell
/// cannot ring, and one the pool has no slot for, leave its commit unknown.
#[test]
fn a_write_that_cannot_go_on() {
    let rig = Rig::new(4);
    let job = Job::new(data(8, 0));
    rig.lend(|io| {
        let invalid = |result: ClientResult, what: &str| {
            assert_eq!((result.error, result.terminal), (libc::EINVAL, false));
            assert_eq!(rig.agent.pop(), Ok(None), "{what}");
            assert_eq!((rig.out(), port_rig::rung().len()), (0, 0), "{what}");
        };
        let length = job.source.len();
        // SAFETY: the job keeps its source unchanged, and nothing is read.
        unsafe {
            let short = [WriteExtent {
                offset: OFFSET,
                length: length as u64 - 1,
            }];
            invalid(
                write(io, ID, HANDLE, &short, &job.segments, length),
                "ranges that do not hold the data",
            );
            invalid(
                write(io, ID, HANDLE, &[], &job.segments, length),
                "no range",
            );
            invalid(
                write(io, ID, HANDLE, &job.extents, &job.segments[..73], length),
                "segments short of the data",
            );
            invalid(
                write(io, ID, HANDLE, &job.extents, &job.segments, length - 1),
                "segments past the data",
            );
            let null = [Segment {
                bytes: ptr::null(),
                length,
            }];
            invalid(
                write(io, ID, HANDLE, &job.extents, &null, length),
                "a segment with no bytes",
            );
            invalid(
                write(io, ID, HANDLE, &job.extents, &[], 0),
                "ranges of no data",
            );
        }
        // The doorbell cannot ring: nothing is opened.
        port_rig::deafen(libc::EPIPE);
        let result = job.write(io, ID);
        assert_eq!((result.error, result.terminal), (libc::EPIPE, true));
        assert_eq!((rig.agent.pop(), rig.out()), (Ok(None), 0));
        port_rig::deafen(0);
        // Nine cells find four slots, and nobody takes a cell.
        let result = job.write(io, ID);
        assert_eq!((result.error, result.terminal), (libc::ENOBUFS, true));
        assert_eq!(rig.out(), 4);
    });
}
