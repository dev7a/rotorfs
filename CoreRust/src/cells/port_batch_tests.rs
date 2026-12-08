//! The batch engine on the port, against a scripted Agent on the other
//! mapping of the lane's region (port_rig.rs). The test's thread runs the
//! batch; the Agent's thread lands each entry's cells and counts them ready
//! once the entry before was delivered, so each case runs the same way each
//! time.
use super::*;
use crate::{
    cache::{self, Cache},
    cells::port_rig::{self, DOORBELLS, Gate, LOST, PAYLOAD, Rig, SLOT, pattern, play},
    region::Slot,
};
use std::sync::{Mutex, atomic::Ordering};

/// A slab with room for two full batches and more.
const SLOTS: u16 = 420;
const KIND_DATA: u32 = protocol::TLShareCellKindData;
const PAGE: u32 = 16 << 10;
const MESSAGE: u32 = 1 << 20;
const CELL_BYTES: u32 = PAYLOAD as u32;
/// What an output holds before its entry is copied.
const FILL: u8 = 0xa5;

/// One batch a case reads: its entries, its banks, and the outputs it
/// lends, which hold FILL until their entry is copied.
struct Job {
    id: u64,
    entries: Vec<ReadBatchEntry>,
    banks: [u32; BATCH],
    expected: Vec<Vec<u8>>,
    outputs: Vec<Vec<u8>>,
    pointers: Vec<*mut u8>,
}
impl Job {
    /// A batch of entries of these lengths, megabytes apart in three files.
    fn new(id: u64, lengths: &[u32]) -> Self {
        let entries: Vec<_> = lengths
            .iter()
            .enumerate()
            .map(|(index, &length)| ReadBatchEntry {
                handle: 101 + index as u64 % 3,
                offset: (id * 100_000 + index as u64 * 1729 + 71) * 4096,
                length,
            })
            .collect();
        let expected: Vec<_> = entries
            .iter()
            .map(|entry| pattern(entry.handle, entry.offset, entry.length as usize))
            .collect();
        let mut outputs: Vec<_> = lengths
            .iter()
            .map(|&length| vec![FILL; length as usize])
            .collect();
        let pointers = outputs
            .iter_mut()
            .map(|output| output.as_mut_ptr())
            .collect();
        Self {
            id,
            entries,
            banks: std::array::from_fn(|index| 23 - 2 * index as u32),
            expected,
            outputs,
            pointers,
        }
    }
    fn pending(&self) -> Pending {
        Pending::new(self.id, self.entries.clone(), self.banks)
    }
    /// The batch's cells.
    fn cells(&self) -> usize {
        table(&self.entries, self.entries.len() - 1).end
    }
    /// Whether output `index` holds what it was lent with.
    fn untouched(&self, index: usize) -> bool {
        self.outputs[index]
            .chunks(4096)
            .all(|chunk| chunk == &[FILL; 4096][..chunk.len()])
    }
    /// How many outputs hold their entry: a prefix of them, and the rest
    /// still hold what they were lent with.
    fn copied(&self) -> usize {
        let mut count = 0;
        for (index, (output, expected)) in self.outputs.iter().zip(&self.expected).enumerate() {
            if output == expected {
                assert_eq!(count, index, "copies form a prefix");
                count += 1;
            } else {
                assert!(
                    self.untouched(index),
                    "entry {index} is copied whole or not at all"
                );
            }
        }
        count
    }
}

/// Where each entry's cells end in the batch's sequence.
fn ends(request: &cell::Request) -> Vec<u64> {
    let entries = request.entries();
    (0..entries.len())
        .map(|index| table(entries, index).end as u64)
        .collect()
}
/// The Agent's: lands and counts ready the entries `entries` of the batch
/// on `seat`, each once the one before was delivered, as `delivered` says.
fn serve(
    rig: &Rig,
    seat: usize,
    id: u64,
    request: &cell::Request,
    slots: &[Slot],
    entries: std::ops::Range<usize>,
    delivered: &Gate,
) {
    let ends = ends(request);
    for index in entries {
        let first = index.checked_sub(1).map_or(0, |last| ends[last]);
        rig.land_batch(id, request, slots, first..ends[index]);
        rig.ready(seat, ends[index]);
        delivered.until(index + 1);
    }
}

/// Checks each delivery against its job: the outputs of the delivered
/// entries hold them, and no later output was written.
struct Deliveries<'a> {
    job: &'a Job,
    calls: Vec<(usize, usize)>,
    /// Counts the entries delivered.
    gate: &'a Gate,
}
impl Delivery for Deliveries<'_> {
    fn delivered(&mut self, first: usize, end: usize) {
        assert!(first < end);
        assert_eq!(first, self.calls.last().map_or(0, |last| last.1));
        for index in first..end {
            assert!(
                self.job.outputs[index] == self.job.expected[index],
                "entry {index}"
            );
        }
        for index in end..self.job.entries.len() {
            assert!(self.job.untouched(index), "entry {index} is not ready");
        }
        self.calls.push((first, end));
        self.gate.reach(end);
    }
}

/// Observes a batch's offers of a successor, and opens one at the first.
struct Recorder<'a> {
    io: &'a Io<'a>,
    job: &'a Job,
    /// Each offer: the batch it follows and the entries not yet ready.
    calls: Vec<(u64, usize)>,
    /// The batch to open behind `job`, and what tells its Agent.
    next: Option<(&'a mut Pending, &'a Gate)>,
    /// What each offer returns, when not zero.
    fail: c_int,
}
impl<'a> Recorder<'a> {
    fn new(io: &'a Io<'a>, job: &'a Job) -> Self {
        Self {
            io,
            job,
            calls: Vec::new(),
            next: None,
            fail: 0,
        }
    }
}
impl Successor for Recorder<'_> {
    fn request(&mut self, follows: u64, remaining: usize) -> Result<(), c_int> {
        assert_eq!(follows, self.job.id);
        // The entries not yet ready are within the lead, and the server
        // accepted the batch.
        let entries = &self.job.entries;
        let left = &entries[entries.len() - remaining..];
        let bytes: usize = left.iter().map(|entry| entry.length as usize).sum();
        assert!(bytes <= SUCCESSOR_LEAD_BYTES, "{remaining} entries");
        assert!(remaining < entries.len());
        self.calls.push((follows, remaining));
        if self.fail != 0 {
            return Err(self.fail);
        }
        match self.next.as_mut() {
            Some((pending, opened)) if !pending.sent => {
                let code = submit(self.io, pending);
                opened.reach(1);
                if code == 0 { Ok(()) } else { Err(code) }
            }
            _ => Ok(()),
        }
    }
}

/// What one read of a batch left.
struct Outcome {
    code: c_int,
    slots: [u16; CELLS],
    phases: BatchPhases,
    deliveries: Vec<(usize, usize)>,
}
/// Reads `job` in one call, checking each delivery as it comes.
fn read_job(io: &Io, job: &Job, successor: &mut dyn Successor, delivered: &Gate) -> Outcome {
    let mut deliveries = Deliveries {
        job,
        calls: Vec::new(),
        gate: delivered,
    };
    let mut slots = [0; CELLS];
    let mut phases = BatchPhases::default();
    // SAFETY: the job's outputs outlive the call.
    let code = unsafe {
        read(
            io,
            job.id,
            &job.entries,
            &job.banks[..job.entries.len().min(BATCH)],
            &mut slots,
            &job.pointers,
            &mut phases,
            successor,
            &mut deliveries,
        )
    };
    assert_eq!(phases.requests, 1);
    assert_eq!(phases.miss_entries, job.entries.len() as u64);
    nested(&phases);
    Outcome {
        code,
        slots,
        phases,
        deliveries: deliveries.calls,
    }
}
/// Finishes the opened batch `job`, checking each delivery as it comes.
fn finish_job(
    io: &Io,
    job: &Job,
    pending: &mut Pending,
    delivered: &Gate,
) -> (c_int, [u16; CELLS], Vec<(usize, usize)>) {
    let mut deliveries = Deliveries {
        job,
        calls: Vec::new(),
        gate: delivered,
    };
    let mut slots = [0; CELLS];
    // SAFETY: the job's outputs outlive the call.
    let code = unsafe {
        finish(
            io,
            pending,
            &mut slots,
            &job.pointers,
            &mut (),
            &mut deliveries,
        )
    };
    nested(&pending.phases);
    (code, slots, deliveries.calls)
}
/// A batch's phases are nested in its engine time, and the Agent's work is
/// not counted here.
fn nested(phases: &BatchPhases) {
    assert!(
        phases.engine_ns
            >= phases.control_ns + phases.receive_ns + phases.ack_ns + phases.miss_copy_ns
    );
    assert!(phases.engine_ns >= phases.early_ns);
    assert_eq!((phases.post_ns, phases.verify_ns), (0, 0));
}
/// A finished batch: every output holds its entry, and the batch's slots
/// are the ones its seat listed, in sequence order, each with its cell as
/// the Agent landed it, an entry's at its table.
fn finished(rig: &Rig, job: &Job, slots: &[u16; CELLS], listed: &[u16]) {
    assert_eq!(job.copied(), job.entries.len());
    assert_eq!(&slots[..job.cells()], listed);
    let mut sequence = 0;
    for (index, entry) in job.entries.iter().enumerate() {
        let table = table(&job.entries, index);
        assert_eq!(table.start, sequence);
        assert_eq!(table.len() as u64, cell::cells(u64::from(entry.length)));
        for (part, &slot) in slots[table].iter().enumerate() {
            assert!(!slots[..sequence].contains(&slot), "cell {sequence}");
            let (header, payload) = rig.cell(slot);
            let at = part * PAYLOAD;
            let length = (entry.length as usize - at).min(PAYLOAD);
            assert_eq!(
                (header.kind, header.request, header.sequence),
                (KIND_DATA, job.id, sequence as u64)
            );
            assert_eq!(
                (header.offset, header.payload as usize),
                (entry.offset + at as u64, length)
            );
            assert!(
                payload == job.expected[index][at..at + length],
                "cell {sequence}"
            );
            sequence += 1;
        }
    }
}
fn indices(slots: &[Slot]) -> Vec<u16> {
    slots.iter().map(|slot| slot.index()).collect()
}

/// A batch of twelve entries of mixed sizes is one OPEN that lists a slot
/// for each cell: every entry is copied and delivered once it is ready, in
/// order, the entries that became ready together in one delivery, and no
/// cell is read before the Agent counted it. The batch's slots pass to the
/// caller in the order of its data, and its seat is free.
#[test]
fn entries_are_copied_and_delivered_as_they_become_ready() {
    let lengths = [
        1,
        PAGE,
        CELL_BYTES,
        CELL_BYTES + 1,
        MESSAGE,
        3 * CELL_BYTES - 5,
        PAGE,
        MESSAGE - 1,
        7,
        2 * CELL_BYTES,
        PAGE,
        MESSAGE,
    ];
    let rig = Rig::new(SLOTS);
    let job = Job::new(7, &lengths);
    let entries = job.entries.clone();
    let delivered = Gate::new();
    let listed = Mutex::new(Vec::new());
    let outcome = rig.lend(|io| {
        play(
            || {
                let (request, slots) = rig.admit(0, 7);
                assert_eq!(request.entries(), &entries[..]);
                *listed.lock().unwrap() = indices(&slots);
                // What a slot holds before its cell landed is never read.
                for (sequence, &slot) in slots.iter().enumerate() {
                    rig.land(slot, 99, sequence as u64, 0, &[0x5a; PAYLOAD]);
                }
                let ends = ends(&request);
                // The first three entries become ready together.
                rig.land_batch(7, &request, &slots, 0..ends[2]);
                rig.ready(0, ends[2]);
                delivered.until(3);
                serve(&rig, 0, 7, &request, &slots, 3..12, &delivered);
                rig.agent.finish(0, 0, false, None);
            },
            || read_job(io, &job, &mut (), &delivered),
        )
    });
    assert_eq!(outcome.code, 0);
    assert_eq!(outcome.phases.early_polls, 0);
    let mut deliveries = vec![(0, 3)];
    deliveries.extend((3..12).map(|index| (index, index + 1)));
    assert_eq!(outcome.deliveries, deliveries);
    let listed = listed.into_inner().unwrap();
    assert_eq!(listed.len(), 61);
    finished(&rig, &job, &outcome.slots, &listed);
    // One doorbell rang, for the port's first OPEN.
    assert_eq!(port_rig::rung(), [DOORBELLS + 1]);
    assert_eq!(rig.agent.pop(), Ok(None));
    // The batch's slots are the caller's, and its seat is free.
    assert_eq!(rig.out(), 61);
    rig.pool.give(&outcome.slots[..61]);
    let again = Job::new(8, &[PAGE]);
    let outcome = rig.lend(|io| {
        play(
            || {
                let (request, slots) = rig.admit(0, 8);
                serve(&rig, 0, 8, &request, &slots, 0..1, &delivered);
                rig.agent.finish(0, 0, false, None);
            },
            || read_job(io, &again, &mut (), &delivered),
        )
    });
    assert_eq!((outcome.code, again.copied()), (0, 1));
    rig.pool.give(&outcome.slots[..1]);
    assert_eq!(rig.out(), 0);
}

/// The successor is offered once the server accepted the batch and at most
/// the lead of it is not ready, at each entry from there on and once more
/// ahead of the batch's end. One opened at the lead is a second open
/// request, which never rings: the Agent lands its cells on the other seat
/// while the first batch's owner waits, a look finds them, and its own
/// owner finishes it.
#[test]
fn a_successor_is_opened_at_the_lead_and_finished_by_its_owner() {
    let rig = Rig::new(SLOTS);
    let first = Job::new(7, &[MESSAGE; 6]);
    let second = Job::new(8, &[MESSAGE, PAGE, MESSAGE]);
    let behind = second.entries.clone();
    let (delivered, opened, arrived) = (Gate::new(), Gate::new(), Gate::new());
    let listed = Mutex::new((Vec::new(), Vec::new()));
    let mut pending = second.pending();
    rig.lend(|io| {
        play(
            || {
                let (request, slots) = rig.admit(0, 7);
                serve(&rig, 0, 7, &request, &slots, 0..3, &delivered);
                // The offer at the third entry opened the successor, ahead
                // of that entry's delivery.
                opened.until(1);
                let (next, places) = rig.admit(1, 8);
                assert_eq!(next.entries(), &behind[..]);
                *listed.lock().unwrap() = (indices(&slots), indices(&places));
                serve(&rig, 0, 7, &request, &slots, 3..6, &delivered);
                // The server sends the successor's cells behind the first
                // batch's last, before that batch's closing ACK is answered.
                let ends = ends(&next);
                rig.land_batch(8, &next, &places, 0..ends[2]);
                rig.ready(1, ends[0]);
                rig.agent.finish(0, 0, false, None);
                // Its owner takes the first entry, and then the rest.
                arrived.until(1);
                rig.ready(1, ends[2]);
                arrived.until(3);
                rig.agent.finish(1, 0, false, None);
            },
            || {
                let mut recorder = Recorder::new(io, &first);
                recorder.next = Some((&mut pending, &opened));
                let outcome = read_job(io, &first, &mut recorder, &delivered);
                assert_eq!(outcome.code, 0);
                assert_eq!(recorder.calls, [(7, 3), (7, 2), (7, 1), (7, 0), (7, 0)]);
                assert_eq!(
                    outcome.deliveries,
                    (0..6).map(|i| (i, i + 1)).collect::<Vec<_>>()
                );
                assert_eq!(second.copied(), 0, "nothing of the successor is copied");
                let (ahead, places) = listed.lock().unwrap().clone();
                finished(&rig, &first, &outcome.slots, &ahead);
                // The look finds the entry the Agent counted meanwhile.
                assert_eq!(progress(io, &mut pending), 0);
                assert_eq!(pending.refusal, 0);
                assert_eq!(
                    (
                        pending.phases.early_polls,
                        pending.phases.early_retired_groups
                    ),
                    (1, 1)
                );
                let (code, slots, deliveries) = finish_job(io, &second, &mut pending, &arrived);
                assert_eq!(code, 0);
                assert_eq!(deliveries, [(0, 1), (1, 3)]);
                finished(&rig, &second, &slots, &places);
            },
        )
    });
    assert_eq!(
        port_rig::rung(),
        [DOORBELLS + 1],
        "the successor never rings"
    );
    assert_eq!(rig.out(), first.cells() + second.cells());
    assert_eq!(rig.agent.pop(), Ok(None));
}

/// A look at an opened batch never waits and copies nothing: it counts the
/// entries that became ready since the look before, and once every cell
/// was ready it looks no more. The cells are copied and delivered only when
/// the batch is finished.
#[test]
fn a_look_counts_ready_entries_and_leaves_the_rest_to_finish() {
    let rig = Rig::new(SLOTS);
    let job = Job::new(5, &[PAGE, MESSAGE, PAGE, 3 * CELL_BYTES]);
    let (looked, counted, delivered) = (Gate::new(), Gate::new(), Gate::new());
    let mut pending = job.pending();
    let slots = rig.lend(|io| {
        // A batch is opened once, and only an opened one is looked at or
        // finished.
        assert_eq!(progress(io, &mut pending), libc::EINVAL);
        let mut none = [0; CELLS];
        // SAFETY: the job's outputs outlive the call.
        let code = unsafe { finish(io, &mut pending, &mut none, &job.pointers, &mut (), &mut ()) };
        assert_eq!(code, libc::EINVAL);
        assert_eq!(submit(io, &mut pending), 0);
        assert_eq!(submit(io, &mut pending), libc::EINVAL);
        assert_eq!(port_rig::rung(), [DOORBELLS + 1]);
        assert_eq!(rig.out(), job.cells());
        play(
            || {
                let (request, slots) = rig.admit(0, 5);
                let ends = ends(&request);
                looked.until(1);
                rig.land_batch(5, &request, &slots, 0..ends[3]);
                rig.ready(0, ends[1]);
                counted.reach(1);
                looked.until(2);
                rig.ready(0, ends[3]);
                counted.reach(2);
                delivered.until(4);
                rig.agent.finish(0, 0, false, None);
            },
            || {
                let seen = |pending: &Pending| {
                    let phases = &pending.phases;
                    (phases.early_polls, phases.early_retired_groups)
                };
                // Nothing is ready before the Agent counted it.
                assert_eq!(progress(io, &mut pending), 0);
                assert_eq!(seen(&pending), (1, 0));
                looked.reach(1);
                counted.until(1);
                assert_eq!(progress(io, &mut pending), 0);
                assert_eq!(seen(&pending), (2, 2));
                looked.reach(2);
                counted.until(2);
                assert_eq!(progress(io, &mut pending), 0);
                assert_eq!(seen(&pending), (3, 4));
                // Every cell was ready: no further look.
                assert_eq!(progress(io, &mut pending), 0);
                assert_eq!(seen(&pending), (3, 4));
                assert_eq!(job.copied(), 0, "a look copies nothing");
                let (code, slots, deliveries) = finish_job(io, &job, &mut pending, &delivered);
                assert_eq!((code, deliveries), (0, vec![(0, 4)]));
                assert_eq!(job.copied(), 4);
                slots
            },
        )
    });
    assert_eq!(rig.out(), job.cells());
    rig.pool.give(&slots[..job.cells()]);
    assert_eq!(rig.out(), 0);
}

/// A batch the server refuses fails with the server's errno: nothing is
/// copied, nothing goes behind it, and its slots are back in the pool. The
/// request is closed, and the port goes on.
#[test]
fn a_refused_batch_returns_the_servers_errno_and_its_slots() {
    let rig = Rig::new(SLOTS);
    let job = Job::new(7, &[PAGE, MESSAGE, PAGE]);
    let delivered = Gate::new();
    rig.lend(|io| {
        let (outcome, offers) = play(
            || {
                rig.admit(0, 7);
                rig.agent.finish(0, libc::ESTALE as u32, true, None);
            },
            || {
                let mut recorder = Recorder::new(io, &job);
                let outcome = read_job(io, &job, &mut recorder, &delivered);
                (outcome, recorder.calls)
            },
        );
        assert_eq!(outcome.code, libc::ESTALE);
        assert_eq!((outcome.deliveries.len(), offers.len()), (0, 0));
        assert_eq!((job.copied(), rig.out()), (0, 0));
        assert_eq!(io.port.ended(), 0);
        // The lane's next batch takes the seat.
        let next = Job::new(8, &[PAGE, PAGE]);
        let outcome = play(
            || {
                let (request, slots) = rig.admit(0, 8);
                serve(&rig, 0, 8, &request, &slots, 0..2, &delivered);
                rig.agent.finish(0, 0, false, None);
            },
            || read_job(io, &next, &mut (), &delivered),
        );
        assert_eq!((outcome.code, next.copied()), (0, 2));
        rig.pool.give(&outcome.slots[..2]);
    });
    assert_eq!(rig.out(), 0);
}

/// The server's refusal of a successor is the successor's own: the batch
/// ahead of it finishes, the look that finds the refusal succeeds and
/// records it, and the successor's owner fails with it, whether a look
/// found it first or not. Its slots are back in the pool.
#[test]
fn a_refused_successor_fails_only_its_own_owner() {
    for look in [true, false] {
        let rig = Rig::new(SLOTS);
        let first = Job::new(7, &[PAGE, PAGE]);
        let second = Job::new(8, &[MESSAGE, MESSAGE]);
        let (delivered, opened) = (Gate::new(), Gate::new());
        let mut pending = second.pending();
        rig.lend(|io| {
            let outcome = play(
                || {
                    let (request, slots) = rig.admit(0, 7);
                    serve(&rig, 0, 7, &request, &slots, 0..1, &delivered);
                    opened.until(1);
                    rig.admit(1, 8);
                    rig.agent.finish(1, libc::EACCES as u32, true, None);
                    serve(&rig, 0, 7, &request, &slots, 1..2, &delivered);
                    rig.agent.finish(0, 0, false, None);
                },
                || {
                    let mut recorder = Recorder::new(io, &first);
                    recorder.next = Some((&mut pending, &opened));
                    read_job(io, &first, &mut recorder, &delivered)
                },
            );
            assert_eq!((outcome.code, first.copied()), (0, 2));
            assert_eq!(rig.out(), 2 + second.cells());
            if look {
                assert_eq!(progress(io, &mut pending), 0);
                assert_eq!(pending.refusal, libc::EACCES);
                assert_eq!(rig.out(), 2, "the refused batch's slots are back");
                // A refused batch is looked at no more.
                assert_eq!(progress(io, &mut pending), 0);
                assert_eq!(pending.phases.early_polls, 1);
            }
            let (code, _, deliveries) = finish_job(io, &second, &mut pending, &delivered);
            assert_eq!((code, deliveries.len()), (libc::EACCES, 0), "{look}");
            assert_eq!((second.copied(), rig.out()), (0, 2));
            assert_eq!(io.port.ended(), 0);
            rig.pool.give(&outcome.slots[..2]);
        });
        assert_eq!(rig.out(), 0);
    }
}

/// A batch whose wait passes its deadline fails with EIO, and alone: the
/// port gave the batch up, its seat is free and its slots are back in the
/// pool, the entries that were delivered hold their final bytes, and the
/// port goes on to read the next batch.
#[test]
fn a_batch_given_up_at_its_deadline_is_eio_and_returns_its_slots() {
    let rig = Rig::new(SLOTS);
    let job = Job::new(7, &[PAGE, MESSAGE, PAGE]);
    let delivered = Gate::new();
    let _clock = port_rig::freeze(500.);
    rig.lend(|io| {
        let outcome = play(
            || {
                let (request, slots) = rig.admit(0, 7);
                serve(&rig, 0, 7, &request, &slots, 0..1, &delivered);
                // The second entry never becomes ready.
                rig.give_up(0, 7);
            },
            || read_job(io, &job, &mut (), &delivered),
        );
        assert_eq!(outcome.code, libc::EIO);
        assert_eq!(outcome.deliveries, [(0, 1)]);
        assert_eq!((job.copied(), rig.out()), (1, 0));
        assert_eq!((io.port.ended(), rig.agent.pop()), (0, Ok(None)));

        // The wait for a batch's end, behind its last entry.
        let job = Job::new(8, &[PAGE, PAGE]);
        let outcome = play(
            || {
                let (request, slots) = rig.admit(0, 8);
                serve(&rig, 0, 8, &request, &slots, 0..2, &delivered);
                rig.give_up(0, 8);
            },
            || read_job(io, &job, &mut (), &delivered),
        );
        assert_eq!((outcome.code, job.copied(), rig.out()), (libc::EIO, 2, 0));
        assert_eq!(io.port.ended(), 0);

        // The port goes on.
        let next = Job::new(9, &[PAGE, MESSAGE]);
        let outcome = play(
            || {
                let (request, slots) = rig.admit(0, 9);
                serve(&rig, 0, 9, &request, &slots, 0..2, &delivered);
                rig.agent.finish(0, 0, false, None);
            },
            || read_job(io, &next, &mut (), &Gate::new()),
        );
        assert_eq!((outcome.code, next.copied()), (0, 2));
    });
}

/// A batch the Agent failed, its retries spent, fails with EIO: the
/// entries that were delivered hold their final bytes, nothing more is
/// copied, and the batch's slots are back in the pool. The port goes on.
#[test]
fn a_batch_the_agent_failed_is_eio_and_returns_its_slots() {
    let rig = Rig::new(SLOTS);
    let job = Job::new(7, &[PAGE, MESSAGE, PAGE, MESSAGE]);
    let delivered = Gate::new();
    rig.lend(|io| {
        let outcome = play(
            || {
                let (request, slots) = rig.admit(0, 7);
                serve(&rig, 0, 7, &request, &slots, 0..2, &delivered);
                // The third entry lands, and never intact.
                rig.land_batch(7, &request, &slots, 17..18);
                rig.agent.finish(0, libc::EIO as u32, false, None);
            },
            || read_job(io, &job, &mut (), &delivered),
        );
        assert_eq!(outcome.code, libc::EIO);
        assert_eq!(outcome.deliveries, [(0, 1), (1, 2)]);
        assert_eq!((job.copied(), rig.out()), (2, 0));
        assert_eq!(io.port.ended(), 0);

        // An opened batch that failed under a look returns the Agent's
        // errno to the look, and its owner then fails with EIO.
        let job = Job::new(8, &[PAGE, PAGE]);
        let mut pending = job.pending();
        assert_eq!(submit(io, &mut pending), 0);
        rig.admit(0, 8);
        rig.agent.finish(0, libc::EIO as u32, false, None);
        assert_eq!(progress(io, &mut pending), libc::EIO);
        assert_eq!(rig.out(), 0);
        let (code, _, deliveries) = finish_job(io, &job, &mut pending, &delivered);
        assert_eq!((code, deliveries.len(), job.copied()), (libc::EIO, 0, 0));

        // The port goes on.
        let next = Job::new(9, &[PAGE]);
        let outcome = play(
            || {
                let (request, slots) = rig.admit(0, 9);
                rig.land_batch(9, &request, &slots, 0..1);
                rig.ready(0, 1);
            },
            || {
                let mut refuse = Recorder::new(io, &next);
                refuse.fail = libc::ENOSPC;
                read_job(io, &next, &mut refuse, &Gate::new())
            },
        );
        // A successor that cannot be opened fails the batch ahead of it
        // with its error, ahead of the entry's copy: the request stays
        // open, and its slot stays out of the pool.
        assert_eq!((outcome.code, next.copied()), (libc::ENOSPC, 0));
        assert_eq!(rig.out(), 1);
    });
}

/// A region the Agent lost, and a reader that stopped, end a batch that
/// waits: EIO, with what was delivered standing. The port ended, and the
/// batch's slots stay out of the pool, which goes with the region. A batch
/// that opens on the port afterwards fails with EIO as well, whatever
/// ended the port.
#[test]
fn a_lost_region_and_a_stop_end_a_batch() {
    for (stop, ended) in [(false, libc::EIO), (true, libc::ECANCELED)] {
        let rig = Rig::new(SLOTS);
        let job = Job::new(7, &[PAGE, MESSAGE, PAGE]);
        let delivered = Gate::new();
        rig.lend(|io| {
            let outcome = play(
                || {
                    let (request, slots) = rig.admit(0, 7);
                    serve(&rig, 0, 7, &request, &slots, 0..1, &delivered);
                    // The batch's owner waits for the second entry.
                    rig.asleep(0);
                    if stop {
                        rig.dead.store(libc::ECANCELED, Ordering::Relaxed);
                    } else {
                        rig.agent.set_state(LOST, libc::ENETDOWN as u32);
                    }
                },
                || read_job(io, &job, &mut (), &delivered),
            );
            assert_eq!(outcome.code, libc::EIO, "{stop}");
            assert_eq!(outcome.deliveries, [(0, 1)]);
            assert_eq!(job.copied(), 1);
            assert_eq!(io.port.ended(), ended);
            assert_eq!(rig.out(), job.cells(), "a port that ended keeps the slots");
            // Nothing opens on a port that ended, and nothing more is
            // taken from its pool.
            let next = Job::new(8, &[PAGE]);
            let outcome = read_job(io, &next, &mut (), &delivered);
            assert_eq!((outcome.code, rig.out()), (libc::EIO, job.cells()));
            let mut pending = Job::new(9, &[PAGE]).pending();
            assert_eq!(submit(io, &mut pending), libc::EIO);
            assert_eq!(progress(io, &mut pending), libc::EINVAL);
            assert_eq!(rig.out(), job.cells());
        });
    }
}

/// A region lost under an opened batch ends its look and its owner with
/// EIO, whatever errno the Agent stored for the link, or none.
#[test]
fn a_lost_region_ends_an_opened_batch() {
    let rig = Rig::new(SLOTS);
    let job = Job::new(7, &[PAGE, PAGE]);
    let mut pending = job.pending();
    rig.lend(|io| {
        assert_eq!(submit(io, &mut pending), 0);
        rig.admit(0, 7);
        rig.agent.set_state(LOST, 0);
        assert_eq!(progress(io, &mut pending), libc::EIO);
        let (code, _, deliveries) = finish_job(io, &job, &mut pending, &Gate::new());
        assert_eq!((code, deliveries.len(), job.copied()), (libc::EIO, 0, 0));
        assert_eq!(rig.out(), 2);
    });
}

/// A batch that breaks a rule is refused before anything is opened, and so
/// is one the pool has no slots for or whose doorbell cannot ring: no slot
/// is taken, and the Agent hears nothing.
#[test]
fn a_batch_that_cannot_open_takes_no_slot() {
    let rig = Rig::new(8);
    let delivered = Gate::new();
    rig.lend(|io| {
        let quiet = |what: &str| {
            assert_eq!(rig.agent.pop(), Ok(None), "{what}");
            assert_eq!(port_rig::rung(), [0; 0], "{what}");
            assert_eq!(rig.out(), 0, "{what}");
        };
        let refused = |job: &Job, what: &str| {
            let outcome = read_job(io, job, &mut (), &delivered);
            assert_eq!(outcome.code, libc::EINVAL, "{what}");
            let mut pending = job.pending();
            assert_eq!(submit(io, &mut pending), libc::EINVAL, "{what}");
            quiet(what);
        };
        refused(&Job::new(0, &[PAGE]), "an ID of 0");
        refused(&Job::new(1, &[PAGE; 13]), "more entries than a batch has");
        let mut job = Job::new(1, &[PAGE, PAGE]);
        job.banks[1] = job.banks[0];
        refused(&job, "a bank twice");
        let mut job = Job::new(1, &[PAGE]);
        job.banks[0] = cache::TLRemoteReaderCacheBankCount as u32;
        refused(&job, "no bank of the cache");
        let mut job = Job::new(1, &[PAGE]);
        job.entries[0].handle = 0;
        refused(&job, "no handle");
        let mut job = Job::new(1, &[PAGE]);
        job.entries[0].length = MESSAGE + 1;
        refused(&job, "more than a message");
        let mut job = Job::new(1, &[PAGE]);
        job.entries[0].offset = i64::MAX as u64;
        refused(&job, "past a signed offset");
        // An output for every entry, and none null.
        let job = Job::new(1, &[PAGE, PAGE]);
        let mut slots = [0; CELLS];
        for outputs in [&job.pointers[..1], &[job.pointers[0], ptr::null_mut()][..]] {
            // SAFETY: nothing is copied.
            let code = unsafe {
                read(
                    io,
                    1,
                    &job.entries,
                    &job.banks[..2],
                    &mut slots,
                    outputs,
                    &mut BatchPhases::default(),
                    &mut (),
                    &mut (),
                )
            };
            assert_eq!(code, libc::EINVAL);
            quiet("outputs");
        }
        // No entry at all.
        // SAFETY: nothing is copied.
        let code = unsafe {
            read(
                io,
                1,
                &[],
                &[],
                &mut slots,
                &[],
                &mut BatchPhases::default(),
                &mut (),
                &mut (),
            )
        };
        assert_eq!(code, libc::EINVAL);
        quiet("no entry");

        // Nine cells find eight slots.
        let large = Job::new(1, &[9 * CELL_BYTES]);
        let outcome = read_job(io, &large, &mut (), &delivered);
        assert_eq!(outcome.code, libc::ENOBUFS);
        let mut pending = large.pending();
        assert_eq!(submit(io, &mut pending), libc::ENOBUFS);
        quiet("too few slots");
        // An opened batch that never opened has no seat to finish on.
        let (code, _, _) = finish_job(io, &large, &mut pending, &delivered);
        assert_eq!(code, libc::EIO);

        // The doorbell cannot ring.
        port_rig::deafen(libc::EPIPE);
        let job = Job::new(1, &[PAGE, PAGE]);
        let outcome = read_job(io, &job, &mut (), &delivered);
        assert_eq!(outcome.code, libc::EPIPE);
        let mut pending = job.pending();
        assert_eq!(submit(io, &mut pending), libc::EPIPE);
        assert!(pending.sent);
        quiet("no doorbell");
        assert_eq!(job.copied(), 0);
    });
}

/// The slots of a finished batch are the tables of its banks: the cache
/// takes them with the banks, serves each entry from them, and returns
/// them to the pool they came from.
#[test]
fn a_finished_batch_hands_its_slots_to_the_cache() {
    let rig = Rig::new(cache::SLOTS as u16);
    let job = Job::new(7, &[MESSAGE, PAGE, CELL_BYTES + 9, 1]);
    let delivered = Gate::new();
    let mut cache = Box::<Cache>::default();
    let bytes = cache::SLOTS * SLOT;
    let pool = cache.pool(rig.port.slab(), bytes, SLOT as u32).unwrap();
    let banks = cache.reserve_batch(job.entries.len()).unwrap();
    let outcome = rig.lend(|io| {
        let lent = Io {
            port: io.port,
            pool: &pool,
            control: io.control,
            doorbell: io.doorbell,
            live: io.live,
        };
        let mut deliveries = Deliveries {
            job: &job,
            calls: Vec::new(),
            gate: &delivered,
        };
        let mut slots = [0; CELLS];
        let code = play(
            || {
                let (request, slots) = rig.admit(0, 7);
                serve(&rig, 0, 7, &request, &slots, 0..4, &delivered);
                rig.agent.finish(0, 0, false, None);
            },
            // SAFETY: the job's outputs outlive the call.
            || unsafe {
                read(
                    &lent,
                    7,
                    &job.entries,
                    &banks[..4],
                    &mut slots,
                    &job.pointers,
                    &mut BatchPhases::default(),
                    &mut (),
                    &mut deliveries,
                )
            },
        );
        (code, slots)
    });
    assert_eq!((outcome.0, job.copied()), (0, 4));
    let cells = job.cells();
    assert_eq!(pool.free(), cache::SLOTS - cells);
    assert!(cache.finish_batch(&job.entries, &banks[..4], &outcome.1[..cells]));
    cache.release_batch(&banks[..4]);
    for (entry, expected) in job.entries.iter().zip(&job.expected) {
        cache.select(entry.handle, entry.offset, 0);
        let (code, view) = cache.prepare(entry.offset, true);
        assert_eq!(u64::from(code), cache::RotorFSCacheHit);
        let mut read = vec![0; entry.length as usize];
        // SAFETY: the pinned bank's slots hold its cells in the live slab.
        assert!(unsafe {
            cache::copy_bytes(
                &view.unwrap(),
                Some(&rig.port),
                rig.port.slab(),
                bytes,
                SLOT as u32,
                entry.offset,
                read.as_mut_ptr(),
                read.len(),
            )
        });
        assert!(&read == expected);
    }
    assert_eq!(pool.free(), cache::SLOTS - cells);
    cache.reset();
    assert_eq!(pool.free(), cache::SLOTS);
}
