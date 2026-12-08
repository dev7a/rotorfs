//! The stream read on the port, against a scripted Agent on the other
//! mapping of the lane's region (port_rig.rs) and a made-up cache. The
//! test's thread runs the read; the Agent's thread lands each group's cells
//! and counts them ready once the bank before was published, so each case
//! runs the same way each time.
use super::*;
use crate::{
    cells::port_rig::{self, DOORBELLS, Gate, LOST, Rig, pattern, play},
    region::Slot,
};
use std::{
    cell::{Cell, RefCell},
    ops::Range,
    sync::{Mutex, atomic::Ordering},
};

const BANKS: usize = cache::TLRemoteReaderRangeBankCount as usize;
/// A slab with room for a range's banks and more.
const SLOTS: u16 = (CELLS + 16) as u16;
/// The banks a read is given, in the order of its data.
const ORDER: [u32; BANKS] = [7, 3, 1, 5, 0, 6, 2, 4];
const HANDLE: u64 = 17;
const OFFSET: u64 = 37;
const CELL_BYTES: usize = PAYLOAD as usize;
/// A full bank's bytes.
const BANK: usize = GROUP * CELL_BYTES;
const KIND_DATA: u32 = protocol::TLShareCellKindData;

/// The banks of a read of `length` bytes.
fn banks(length: usize) -> &'static [u32] {
    &ORDER[..length.div_ceil(BANK)]
}

/// One published bank: its range, and the slots of its cells.
type Bank = (u32, u64, u32, Vec<u16>);

/// The made-up cache of one read, which checks each bank it is given.
struct Bench<'a> {
    rig: &'a Rig,
    id: u64,
    /// What the lane's fence answers before a read's OPEN.
    fenced: Cell<c_int>,
    /// Each published bank: its range and its slots.
    published: RefCell<Vec<Bank>>,
    discarded: RefCell<Vec<u32>>,
    rearmed: RefCell<Vec<Vec<u32>>>,
    /// The bank whose publication the cache refuses.
    refuse: Cell<Option<u32>>,
    /// The cache reserves no bank again.
    disarmed: Cell<bool>,
    /// Counts the banks published.
    gate: &'a Gate,
}
impl<'a> Bench<'a> {
    fn new(rig: &'a Rig, id: u64, gate: &'a Gate) -> Self {
        Self {
            rig,
            id,
            fenced: Cell::new(0),
            published: RefCell::default(),
            discarded: RefCell::default(),
            rearmed: RefCell::default(),
            refuse: Cell::new(None),
            disarmed: Cell::new(false),
            gate,
        }
    }
    /// The slots the published banks hold.
    fn held(&self) -> Vec<u16> {
        let published = self.published.borrow();
        published.iter().flat_map(|bank| bank.3.clone()).collect()
    }
    fn read(&self, io: &Io, length: usize) -> c_int {
        read(io, self, self.id, HANDLE, OFFSET, length, banks(length))
    }
}
impl ReadState for Bench<'_> {
    fn ready(&self) -> c_int {
        self.fenced.get()
    }
    fn publish(&self, bank: u32, offset: u64, length: u32, slots: &[u16]) -> bool {
        if self.refuse.get() == Some(bank) {
            return false;
        }
        // The bank's cells are in its slots, in the order of its data, each
        // as the Agent landed it.
        let mut at = offset;
        for &slot in slots {
            let (header, payload) = self.rig.cell(slot);
            assert_eq!(
                (header.kind, header.request, header.offset),
                (KIND_DATA, self.id, at)
            );
            assert_eq!(header.sequence, (at - OFFSET) / PAYLOAD);
            assert!(payload == pattern(HANDLE, at, payload.len()), "at {at}");
            at += payload.len() as u64;
        }
        assert_eq!(at - offset, u64::from(length));
        let mut published = self.published.borrow_mut();
        published.push((bank, offset, length, slots.to_vec()));
        self.gate.reach(published.len());
        true
    }
    fn discard(&self, bank: u32) {
        self.discarded.borrow_mut().push(bank);
    }
    fn rearm(&self, banks: &[u32]) -> bool {
        self.rearmed.borrow_mut().push(banks.to_vec());
        !self.disarmed.get()
    }
}

/// The Agent's: takes the OPEN of read `id` of `length` bytes, checked as
/// the test gave it.
fn admit(rig: &Rig, id: u64, length: usize) -> (cell::Request, Vec<Slot>) {
    let (request, slots) = rig.admit(0, id);
    assert_eq!(
        request,
        cell::Request {
            operation: protocol::TLShareCellOperationRead,
            handle: HANDLE,
            offset: OFFSET,
            length: length as u64,
            ..Default::default()
        }
    );
    assert_eq!(slots.len() as u64, cell::cells(length as u64));
    (request, slots)
}
/// The Agent's: lands and counts ready the groups `groups` of the read,
/// each once the bank before was published, as `published` says.
fn serve(
    rig: &Rig,
    id: u64,
    request: &cell::Request,
    slots: &[Slot],
    groups: Range<usize>,
    published: &Gate,
) {
    for group in groups {
        let end = slots.len().min((group + 1) * GROUP) as u64;
        rig.land_read(id, request, slots, (group * GROUP) as u64..end);
        rig.ready(0, end);
        published.until(group + 1);
    }
}
/// Every bank of a read of `length` bytes whose seat listed `slots`, as the
/// cache publishes it.
fn published(length: usize, slots: &[u16]) -> Vec<Bank> {
    let table = slots.chunks(GROUP);
    table
        .zip(banks(length))
        .enumerate()
        .map(|(group, (slots, &bank))| {
            let bytes = (length - group * BANK).min(BANK) as u32;
            let offset = OFFSET + (group * BANK) as u64;
            (bank, offset, bytes, slots.to_vec())
        })
        .collect()
}
fn indices(slots: &[Slot]) -> Vec<u16> {
    slots.iter().map(|slot| slot.index()).collect()
}

/// A read is one OPEN that lists a slot for each cell. Each bank is
/// published once the Agent counted its group ready, in the order of the
/// read's data and with the slots its cells are in, while later groups
/// still land, and the banks of the next window are reserved again at each
/// window's end. The read returns once the Agent ended it, with its seat
/// free.
#[test]
fn a_read_publishes_each_bank_as_its_group_becomes_ready() {
    let lengths = [
        1,
        BANK,
        BANK + 1,
        2 * BANK + 5 * CELL_BYTES + 3,
        4 * BANK,
        BANKS * BANK,
    ];
    for (id, length) in (11..).zip(lengths) {
        let rig = Rig::new(SLOTS);
        let gate = Gate::new();
        let bench = Bench::new(&rig, id, &gate);
        let listed = Mutex::new(Vec::new());
        let groups = banks(length).len();
        let code = rig.lend(|io| {
            play(
                || {
                    let (request, slots) = admit(&rig, id, length);
                    *listed.lock().unwrap() = indices(&slots);
                    if groups > 2 {
                        // Two groups become ready together.
                        rig.land_read(id, &request, &slots, 0..2 * GROUP as u64);
                        rig.ready(0, 2 * GROUP as u64);
                        gate.until(2);
                        serve(&rig, id, &request, &slots, 2..groups, &gate);
                    } else {
                        serve(&rig, id, &request, &slots, 0..groups, &gate);
                    }
                    // Every bank is published before the read's end.
                    rig.agent.finish(0, 0, false, None);
                },
                || bench.read(io, length),
            )
        });
        assert_eq!(code, 0, "{length}");
        let listed = listed.into_inner().unwrap();
        assert_eq!(*bench.published.borrow(), published(length, &listed));
        assert_eq!(*bench.discarded.borrow(), [0; 0]);
        // A window is eight banks (24 MiB), covering a full stream range with
        // no mid-read window rearm.
        assert!(bench.rearmed.borrow().is_empty(), "{length}");
        assert_eq!(port_rig::rung(), [DOORBELLS + 1]);
        assert_eq!(rig.agent.pop(), Ok(None));
        // The banks hold every slot of the read, and its seat is free.
        assert_eq!(rig.out(), listed.len());
        rig.pool.give(&bench.held());
        let again = Bench::new(&rig, id + 100, &gate);
        let code = rig.lend(|io| {
            play(
                || {
                    let (request, slots) = admit(&rig, id + 100, 9);
                    rig.land_read(id + 100, &request, &slots, 0..1);
                    rig.ready(0, 1);
                    rig.agent.finish(0, 0, false, None);
                },
                || again.read(io, 9),
            )
        });
        assert_eq!((code, again.published.borrow().len()), (0, 1));
        rig.pool.give(&again.held());
        assert_eq!(rig.out(), 0);
    }
}

/// A refused read returns the server's errno: nothing is published, its
/// banks are released and its slots are back in the pool. The request is
/// closed, and the lane's next read goes on.
#[test]
fn a_refused_read_returns_the_servers_errno_and_its_slots() {
    let rig = Rig::new(SLOTS);
    let gate = Gate::new();
    let length = 2 * BANK + 1;
    let bench = Bench::new(&rig, 5, &gate);
    rig.lend(|io| {
        let code = play(
            || {
                admit(&rig, 5, length);
                rig.agent.finish(0, libc::ENOENT as u32, true, None);
            },
            || bench.read(io, length),
        );
        assert_eq!(code, libc::ENOENT);
        assert_eq!(bench.published.borrow().len(), 0);
        assert_eq!(*bench.discarded.borrow(), banks(length));
        assert_eq!((rig.out(), io.port.ended()), (0, 0));
        let next = Bench::new(&rig, 6, &gate);
        let code = play(
            || {
                let (request, slots) = admit(&rig, 6, BANK);
                serve(&rig, 6, &request, &slots, 0..1, &gate);
                rig.agent.finish(0, 0, false, None);
            },
            || next.read(io, BANK),
        );
        assert_eq!((code, next.published.borrow().len()), (0, 1));
        rig.pool.give(&next.held());
    });
    assert_eq!(rig.out(), 0);
}

/// A read the Agent failed, its retries spent, is EIO: the banks published
/// before stay published, the others are released, and their groups' slots
/// are back in the pool. The port goes on.
#[test]
fn a_read_the_agent_failed_returns_its_slots_and_discards_its_banks() {
    let rig = Rig::new(SLOTS);
    let gate = Gate::new();
    let length = 4 * BANK + 7;
    let bench = Bench::new(&rig, 5, &gate);
    rig.lend(|io| {
        let code = play(
            || {
                let (request, slots) = admit(&rig, 5, length);
                serve(&rig, 5, &request, &slots, 0..2, &gate);
                // The third group lands, and never intact.
                rig.land_read(5, &request, &slots, 96..144);
                rig.agent.finish(0, libc::EIO as u32, false, None);
            },
            || bench.read(io, length),
        );
        assert_eq!(code, libc::EIO);
        let published = bench.published.borrow();
        let banks = banks(length);
        assert_eq!(
            published.iter().map(|bank| bank.0).collect::<Vec<_>>(),
            banks[..2]
        );
        assert_eq!(*bench.discarded.borrow(), banks[2..]);
        assert_eq!((rig.out(), io.port.ended()), (2 * GROUP, 0));
    });
    rig.pool.give(&bench.held());
    assert_eq!(rig.out(), 0);
}

/// A read whose wait passes its deadline is EIO, and alone: the port gave
/// the read up, the banks published before stay published, the others are
/// released, their groups' slots are back in the pool, and the port goes on
/// to the next read.
#[test]
fn a_read_given_up_at_its_deadline_returns_its_slots_and_discards_its_banks() {
    let rig = Rig::new(SLOTS);
    let gate = Gate::new();
    let length = 3 * BANK;
    let bench = Bench::new(&rig, 5, &gate);
    let _clock = port_rig::freeze(500.);
    rig.lend(|io| {
        let code = play(
            || {
                let (request, slots) = admit(&rig, 5, length);
                serve(&rig, 5, &request, &slots, 0..1, &gate);
                // The second group never becomes ready.
                rig.give_up(0, 5);
            },
            || bench.read(io, length),
        );
        assert_eq!(code, libc::EIO);
        assert_eq!(bench.published.borrow().len(), 1);
        assert_eq!(*bench.discarded.borrow(), banks(length)[1..]);
        assert_eq!((rig.out(), io.port.ended()), (GROUP, 0));
        assert_eq!(rig.agent.pop(), Ok(None));

        // The port goes on.
        let next = Bench::new(&rig, 6, &gate);
        let code = play(
            || {
                let (request, slots) = admit(&rig, 6, BANK);
                rig.land_read(6, &request, &slots, 0..GROUP as u64);
                rig.ready(0, GROUP as u64);
                rig.agent.finish(0, 0, false, None);
            },
            || next.read(io, BANK),
        );
        assert_eq!((code, next.published.borrow().len()), (0, 1));
        rig.pool.give(&next.held());
    });
    rig.pool.give(&bench.held());
    assert_eq!(rig.out(), 0);
}

/// A region the Agent lost, and a reader that stopped, end a read that
/// waits: EIO, with the banks published before standing and the others
/// released. The port ended, and the slots of the groups that never became
/// ready stay out of the pool, which goes with the region. A read that
/// starts on the port afterwards fails with EIO as well, whatever ended the
/// port.
#[test]
fn a_lost_region_and_a_stop_end_a_read() {
    for (stop, ended) in [(false, libc::EIO), (true, libc::ECANCELED)] {
        let rig = Rig::new(SLOTS);
        let gate = Gate::new();
        let length = 3 * BANK;
        let bench = Bench::new(&rig, 5, &gate);
        rig.lend(|io| {
            let code = play(
                || {
                    let (request, slots) = admit(&rig, 5, length);
                    serve(&rig, 5, &request, &slots, 0..1, &gate);
                    // The read waits for its second group.
                    rig.asleep(0);
                    if stop {
                        rig.dead.store(libc::ECANCELED, Ordering::Relaxed);
                    } else {
                        rig.agent.set_state(LOST, libc::ENETDOWN as u32);
                    }
                },
                || bench.read(io, length),
            );
            assert_eq!(code, libc::EIO, "{stop}");
            assert_eq!(io.port.ended(), ended);
            assert_eq!(bench.published.borrow().len(), 1);
            assert_eq!(*bench.discarded.borrow(), banks(length)[1..]);
            assert_eq!(rig.out(), 3 * GROUP, "a port that ended keeps the slots");
            // Nothing opens on a port that ended.
            let next = Bench::new(&rig, 6, &gate);
            assert_eq!(next.read(io, 1), libc::EIO);
            assert_eq!(rig.out(), 3 * GROUP);
        });
    }
}

/// A read that starts after the Agent lost the lane's link fails with EIO
/// at its OPEN, as a read that was open at the loss fails in its wait,
/// whatever errno the link retired with: ENOTCONN for a fenced link is not
/// the read's. So does one that starts after the Agent closed the lane's
/// channel for a fault of the server's. Nothing was opened: the read's
/// slots are back in the pool, no bank is published, and the Agent hears
/// nothing.
#[test]
fn a_read_that_starts_after_the_lane_ended_fails_as_one_open_at_its_end() {
    let faulted = crate::region::TLRegionStateFaulted;
    for (state, error, ended, lost) in [
        (LOST, libc::ENOTCONN, libc::EIO, true),
        (LOST, libc::EPROTO, libc::EIO, true),
        (faulted, libc::EPROTO, libc::EPROTO, false),
    ] {
        let rig = Rig::new(SLOTS);
        let gate = Gate::new();
        let bench = Bench::new(&rig, 5, &gate);
        rig.agent.set_state(state, error as u32);
        rig.lend(|io| {
            assert_eq!(bench.read(io, BANK), libc::EIO, "state {state}");
            assert_eq!((io.port.ended(), io.port.lost()), (ended, lost));
        });
        assert_eq!(bench.published.borrow().len(), 0);
        assert_eq!(rig.out(), 0, "the read that did not open took no slot");
        assert_eq!(rig.agent.pop(), Ok(None));
        assert_eq!(port_rig::rung(), [0; 0], "a port that ended rings nothing");
    }
}

/// A region lost between a read's last bank and its end fails the read,
/// with every bank published.
#[test]
fn a_region_lost_before_the_end_fails_a_read_whose_banks_are_published() {
    let rig = Rig::new(SLOTS);
    let gate = Gate::new();
    let bench = Bench::new(&rig, 5, &gate);
    let code = rig.lend(|io| {
        play(
            || {
                let (request, slots) = admit(&rig, 5, BANK);
                serve(&rig, 5, &request, &slots, 0..1, &gate);
                rig.asleep(0);
                rig.agent.set_state(LOST, libc::ENETDOWN as u32);
            },
            || bench.read(io, BANK),
        )
    });
    assert_eq!(code, libc::EIO);
    assert_eq!(bench.published.borrow().len(), 1);
    assert_eq!(*bench.discarded.borrow(), [0; 0]);
    assert_eq!(rig.out(), GROUP);
}

/// A bank the cache refuses ends the read with ECANCELED, and the group's
/// slots go back to the pool. Banks that cannot be reserved again for the
/// next window end it with EIO. Either way the read's request stays open,
/// and the slots of its other groups stay out of the pool.
#[test]
fn a_read_ends_with_its_cache() {
    let rig = Rig::new(SLOTS);
    let gate = Gate::new();
    let length = 3 * BANK;
    let bench = Bench::new(&rig, 5, &gate);
    bench.refuse.set(Some(ORDER[1]));
    rig.lend(|io| {
        let code = play(
            || {
                let (request, slots) = admit(&rig, 5, length);
                serve(&rig, 5, &request, &slots, 0..1, &gate);
                rig.land_read(5, &request, &slots, 48..96);
                rig.ready(0, 96);
            },
            || bench.read(io, length),
        );
        assert_eq!(code, libc::ECANCELED);
        assert_eq!(bench.published.borrow().len(), 1);
        assert_eq!(rig.out(), 2 * GROUP, "the refused group's slots are back");
        assert_eq!(io.port.ended(), 0);
        // The request stays open on seat 0: a batch finds no seat, and while
        // a second READ can pre-stage on seat 1, a third READ finds no seat
        // and takes no slot.
        let slot = [0_u16; 1];
        assert_eq!(
            io.port.open(
                6,
                &cell::Request {
                    operation: protocol::TLShareCellOperationBatch,
                    count: 1,
                    entries: [protocol::ReadBatchEntry {
                        handle: HANDLE,
                        offset: OFFSET,
                        length: 1,
                    }; protocol::TLShareReadBatchMaximum as usize],
                    ..cell::Request::default()
                },
                &slot,
                io.live,
            ),
            Err(libc::EBUSY)
        );
        let staged = io
            .port
            .open(
                6,
                &cell::Request {
                    operation: protocol::TLShareCellOperationRead,
                    handle: HANDLE,
                    offset: OFFSET,
                    length: 1,
                    ..cell::Request::default()
                },
                &slot,
                io.live,
            )
            .unwrap();
        let next = Bench::new(&rig, 7, &gate);
        assert_eq!(next.read(io, 1), libc::EBUSY);
        assert_eq!(rig.out(), 2 * GROUP);
        let _ = staged;
    });

    // A full 24 MiB (8-bank) read fits in one 384-cell window, so a cache
    // whose rearm would fail is never asked to rearm mid-read.
    let rig = Rig::new(SLOTS);
    let gate = Gate::new();
    let length = BANKS * BANK;
    let bench = Bench::new(&rig, 5, &gate);
    bench.disarmed.set(true);
    let code = rig.lend(|io| {
        play(
            || {
                let (request, slots) = admit(&rig, 5, length);
                serve(&rig, 5, &request, &slots, 0..BANKS, &gate);
                rig.agent.finish(0, 0, false, None);
            },
            || bench.read(io, length),
        )
    });
    assert_eq!(code, 0);
    assert_eq!(bench.published.borrow().len(), BANKS);
    assert!(bench.rearmed.borrow().is_empty());
    rig.pool.give(&bench.held());
    assert_eq!(rig.out(), 0);
}

/// A read checks its lane once, before its OPEN: a fenced lane gets none,
/// and the read answers EIO. A range, banks or a pool that are not a
/// read's are EINVAL, before the check. A read the pool has no slots for,
/// or whose doorbell cannot ring, fails with that error. None of them
/// takes a slot or tells the Agent.
#[test]
fn a_read_that_cannot_open_takes_no_slot() {
    let rig = Rig::new(8);
    let gate = Gate::new();
    let bench = Bench::new(&rig, 5, &gate);
    rig.lend(|io| {
        let quiet = |what: &str| {
            assert_eq!(rig.agent.pop(), Ok(None), "{what}");
            assert_eq!(port_rig::rung(), [0; 0], "{what}");
            assert_eq!(rig.out(), 0, "{what}");
            assert_eq!(bench.published.borrow().len(), 0, "{what}");
        };
        let refused = |offset: u64, length: usize, banks: &[u32], what: &str| {
            let code = read(io, &bench, 5, HANDLE, offset, length, banks);
            assert_eq!(code, libc::EINVAL, "{what}");
            quiet(what);
        };
        bench.fenced.set(libc::ENOTCONN);
        refused(OFFSET, 0, &[], "no byte");
        refused(OFFSET, BANKS * BANK + 1, &[0; BANKS + 1], "past a range");
        refused(i64::MAX as u64, 2, &ORDER[..1], "past a signed offset");
        refused(OFFSET, BANK + 1, &ORDER[..1], "a bank short");
        refused(OFFSET, BANK, &ORDER[..2], "a bank too many");
        refused(OFFSET, BANK + 1, &[3, 3], "a bank twice");
        let beyond = cache::TLRemoteReaderCacheBankCount as u32;
        refused(OFFSET, 1, &[beyond], "no bank of the cache");
        assert_eq!(bench.read(io, 1), libc::EIO, "a fenced lane");
        quiet("a fenced lane");
        bench.fenced.set(0);
        // Nine cells find eight slots.
        assert_eq!(bench.read(io, 8 * CELL_BYTES + 1), libc::ENOBUFS);
        quiet("too few slots");
        port_rig::deafen(libc::EPIPE);
        assert_eq!(bench.read(io, 8 * CELL_BYTES), libc::EPIPE);
        quiet("no doorbell");
    });
}

/// A staged successor stream READ pre-opens on seat 1 while the active READ
/// finishes, promotes inline once seat 0 ends cleanly, and returns every slot
/// when either promoted, declined, or aborted after predecessor failure.
#[test]
fn staged_successor_read_promotes_declines_and_cancels_on_failure() {
    type PublishedBank = (u32, u64, u32, Vec<u16>);
    struct Pipelined<'a> {
        rig: &'a Rig,
        gate: &'a Gate,
        next: RefCell<Option<StagedRange>>,
        promote: Cell<bool>,
        aborted: Cell<usize>,
        published: RefCell<Vec<PublishedBank>>,
        discarded: RefCell<Vec<u32>>,
    }
    impl ReadState for Pipelined<'_> {
        fn ready(&self) -> c_int {
            0
        }
        fn publish(&self, bank: u32, offset: u64, length: u32, slots: &[u16]) -> bool {
            let mut at = offset;
            for &slot in slots {
                let (header, payload) = self.rig.cell(slot);
                assert_eq!((header.kind, header.offset), (KIND_DATA, at));
                assert!(payload == pattern(HANDLE, at, payload.len()));
                at += payload.len() as u64;
            }
            let mut pubd = self.published.borrow_mut();
            pubd.push((bank, offset, length, slots.to_vec()));
            self.gate.reach(pubd.len());
            true
        }
        fn discard(&self, bank: u32) {
            self.discarded.borrow_mut().push(bank);
        }
        fn rearm(&self, _banks: &[u32]) -> bool {
            true
        }
        fn stage_next(&self) -> Option<StagedRange> {
            self.next.borrow_mut().take()
        }
        fn promote_staged(&self) -> bool {
            self.promote.get()
        }
        fn abort_staged(&self) {
            self.aborted.set(self.aborted.get() + 1);
        }
    }

    const TWO_RANGE_SLOTS: u16 = (6 * GROUP + 32) as u16;
    let first_len = 3 * BANK;
    let second_len = 2 * BANK;
    let next_banks = [10, 11, 0, 0, 0, 0, 0, 0];

    // 1. Happy path: staged range 2 pre-opens on seat 1 after bank 1 and
    // promotes inline once range 1 ends on seat 0.
    let rig = Rig::new(TWO_RANGE_SLOTS);
    let gate = Gate::new();
    let cache = Pipelined {
        rig: &rig,
        gate: &gate,
        next: RefCell::new(Some(StagedRange {
            id: 6,
            handle: HANDLE,
            offset: OFFSET + first_len as u64,
            length: second_len as u64,
            banks: next_banks,
            bank_count: 2,
        })),
        promote: Cell::new(true),
        aborted: Cell::new(0),
        published: RefCell::default(),
        discarded: RefCell::default(),
    };
    let code = rig.lend(|io| {
        play(
            || {
                let (req1, slots1) = rig.admit(0, 5);
                serve(&rig, 5, &req1, &slots1, 0..1, &gate);
                // After bank 0 publishes (2 banks left), port_read pre-opens id 6 on seat 1!
                let (req2, slots2) = rig.admit(1, 6);
                assert_eq!(req2.offset, OFFSET + first_len as u64);
                serve(&rig, 5, &req1, &slots1, 1..3, &gate);
                rig.agent.finish(0, 0, false, None);
                // Serve range 2 on seat 1.
                for group in 0..2 {
                    let first = group * GROUP;
                    let end = (group + 1) * GROUP;
                    rig.land_read(6, &req2, &slots2, first as u64..end as u64);
                    rig.ready(1, end as u64);
                    gate.until(3 + group + 1);
                }
                rig.agent.finish(1, 0, false, None);
            },
            || read(io, &cache, 5, HANDLE, OFFSET, first_len, banks(first_len)),
        )
    });
    assert_eq!(code, 0);
    assert_eq!(cache.aborted.get(), 0);
    assert_eq!(cache.published.borrow().len(), 5);
    assert_eq!(rig.out(), 5 * GROUP);

    // 2. Promotion declined (e.g., handle switch / drain / exclusive):
    // seat 1 is cancelled cleanly and all its slots return to the pool.
    let rig = Rig::new(TWO_RANGE_SLOTS);
    let gate = Gate::new();
    let cache = Pipelined {
        rig: &rig,
        gate: &gate,
        next: RefCell::new(Some(StagedRange {
            id: 6,
            handle: HANDLE,
            offset: OFFSET + first_len as u64,
            length: second_len as u64,
            banks: next_banks,
            bank_count: 2,
        })),
        promote: Cell::new(false),
        aborted: Cell::new(0),
        published: RefCell::default(),
        discarded: RefCell::default(),
    };
    let code = rig.lend(|io| {
        play(
            || {
                let (req1, slots1) = rig.admit(0, 5);
                serve(&rig, 5, &req1, &slots1, 0..1, &gate);
                let _ = rig.admit(1, 6);
                serve(&rig, 5, &req1, &slots1, 1..3, &gate);
                rig.agent.finish(0, 0, false, None);
                // port_read declines promotion and sends CANCEL for seat 1 (id 6).
                let cancel = loop {
                    if let Some(d) = rig.agent.pop().unwrap() {
                        break d;
                    }
                    std::thread::yield_now();
                };
                assert_eq!(
                    (cancel.operation, cancel.seat, cancel.id),
                    (region::TLRegionOperationCancel, 1, 6)
                );
                rig.agent.finish(1, libc::ECANCELED as u32, false, None);
            },
            || read(io, &cache, 5, HANDLE, OFFSET, first_len, banks(first_len)),
        )
    });
    assert_eq!(code, 0);
    assert_eq!(cache.aborted.get(), 1);
    assert_eq!(cache.published.borrow().len(), 3);
    assert_eq!(rig.out(), 3 * GROUP, "staged slots returned to pool");

    // 3. Predecessor fails mid-read (e.g. EOF/EIO truncation after bank 0):
    // seat 1 is cancelled cleanly, staged banks aborted, all unpublished slots returned.
    let rig = Rig::new(TWO_RANGE_SLOTS);
    let gate = Gate::new();
    let cache = Pipelined {
        rig: &rig,
        gate: &gate,
        next: RefCell::new(Some(StagedRange {
            id: 6,
            handle: HANDLE,
            offset: OFFSET + first_len as u64,
            length: second_len as u64,
            banks: next_banks,
            bank_count: 2,
        })),
        promote: Cell::new(true),
        aborted: Cell::new(0),
        published: RefCell::default(),
        discarded: RefCell::default(),
    };
    let code = rig.lend(|io| {
        play(
            || {
                let (req1, slots1) = rig.admit(0, 5);
                serve(&rig, 5, &req1, &slots1, 0..1, &gate);
                let _ = rig.admit(1, 6);
                // Fail seat 0 before bank 1 finishes.
                rig.agent.finish(0, libc::EIO as u32, false, None);
                let cancel = loop {
                    if let Some(d) = rig.agent.pop().unwrap() {
                        break d;
                    }
                    std::thread::yield_now();
                };
                assert_eq!(
                    (cancel.operation, cancel.seat, cancel.id),
                    (region::TLRegionOperationCancel, 1, 6)
                );
                rig.agent.finish(1, libc::ECANCELED as u32, false, None);
            },
            || read(io, &cache, 5, HANDLE, OFFSET, first_len, banks(first_len)),
        )
    });
    assert_eq!(code, libc::EIO);
    assert_eq!(cache.aborted.get(), 1);
    assert_eq!(cache.published.borrow().len(), 1);
    assert_eq!(cache.discarded.borrow().len(), 2);
    assert_eq!(rig.out(), GROUP, "only bank 0's slots remain held");
}

/// On a full 8-bank (24 MiB, 384-cell) read, staging triggers once at most
/// `READ_SUCCESSOR_LEAD_GROUPS` (4) banks remain — right after Bank 3 (cell
/// 191) publishes — and retries on later banks if `stage_next` initially
/// declines. Reads of at most one bank never attempt to stage a successor.
#[test]
fn stream_read_stages_at_four_banks_remaining_retries_and_skips_single_bank() {
    struct StageTracker<'a> {
        rig: &'a Rig,
        gate: &'a Gate,
        next: RefCell<Option<StagedRange>>,
        min_published: usize,
        stage_attempts: RefCell<Vec<usize>>,
        published: RefCell<Vec<Bank>>,
    }
    impl ReadState for StageTracker<'_> {
        fn ready(&self) -> c_int {
            0
        }
        fn publish(&self, bank: u32, offset: u64, length: u32, slots: &[u16]) -> bool {
            let mut at = offset;
            for &slot in slots {
                let (header, payload) = self.rig.cell(slot);
                assert_eq!((header.kind, header.offset), (KIND_DATA, at));
                assert!(payload == pattern(HANDLE, at, payload.len()));
                at += payload.len() as u64;
            }
            let mut pubd = self.published.borrow_mut();
            pubd.push((bank, offset, length, slots.to_vec()));
            self.gate.reach(pubd.len());
            true
        }
        fn discard(&self, _bank: u32) {}
        fn rearm(&self, _banks: &[u32]) -> bool {
            true
        }
        fn stage_next(&self) -> Option<StagedRange> {
            let count = self.published.borrow().len();
            self.stage_attempts.borrow_mut().push(count);
            if count < self.min_published {
                return None;
            }
            self.next.borrow_mut().take()
        }
        fn promote_staged(&self) -> bool {
            true
        }
    }

    const FULL_AND_NEXT_SLOTS: u16 = ((BANKS + 2) * GROUP + 32) as u16;
    let first_len = BANKS * BANK;
    let second_len = 2 * BANK;
    let next_banks = [10, 11, 0, 0, 0, 0, 0, 0];

    // 1. Full 8-bank (384-cell) read stages right after Bank 3 publishes
    // (4 banks = 192 cells landed, 4 banks = 192 cells remaining).
    let rig = Rig::new(FULL_AND_NEXT_SLOTS);
    let gate = Gate::new();
    let cache = StageTracker {
        rig: &rig,
        gate: &gate,
        next: RefCell::new(Some(StagedRange {
            id: 6,
            handle: HANDLE,
            offset: OFFSET + first_len as u64,
            length: second_len as u64,
            banks: next_banks,
            bank_count: 2,
        })),
        min_published: 0,
        stage_attempts: RefCell::default(),
        published: RefCell::default(),
    };
    let code = rig.lend(|io| {
        play(
            || {
                let (req1, slots1) = rig.admit(0, 5);
                serve(&rig, 5, &req1, &slots1, 0..4, &gate);
                // After Bank 3 publishes (cell 191, 4 banks left), seat 1 opens!
                let (req2, slots2) = rig.admit(1, 6);
                assert_eq!(req2.offset, OFFSET + first_len as u64);
                serve(&rig, 5, &req1, &slots1, 4..BANKS, &gate);
                rig.agent.finish(0, 0, false, None);
                for group in 0..2 {
                    let first = group * GROUP;
                    let end = (group + 1) * GROUP;
                    rig.land_read(6, &req2, &slots2, first as u64..end as u64);
                    rig.ready(1, end as u64);
                    gate.until(BANKS + group + 1);
                }
                rig.agent.finish(1, 0, false, None);
            },
            || read(io, &cache, 5, HANDLE, OFFSET, first_len, banks(first_len)),
        )
    });
    assert_eq!(code, 0);
    // Fired once at Bank 3 of READ 5 (4 published = 4 banks remaining), then
    // once at Bank 0 of the promoted 2-bank READ 6 (9 published = 1 bank remaining).
    assert_eq!(*cache.stage_attempts.borrow(), vec![4, 9]);
    assert_eq!(cache.published.borrow().len(), BANKS + 2);
    assert_eq!(rig.out(), (BANKS + 2) * GROUP);

    // 2. If stage_next() declines at Bank 3 (published == 4), port_read retries
    // after Bank 4 (published == 5) and pre-opens seat 1 before Bank 5 lands.
    let rig = Rig::new(FULL_AND_NEXT_SLOTS);
    let gate = Gate::new();
    let cache = StageTracker {
        rig: &rig,
        gate: &gate,
        next: RefCell::new(Some(StagedRange {
            id: 6,
            handle: HANDLE,
            offset: OFFSET + first_len as u64,
            length: second_len as u64,
            banks: next_banks,
            bank_count: 2,
        })),
        min_published: 5,
        stage_attempts: RefCell::default(),
        published: RefCell::default(),
    };
    let code = rig.lend(|io| {
        play(
            || {
                let (req1, slots1) = rig.admit(0, 5);
                serve(&rig, 5, &req1, &slots1, 0..5, &gate);
                // Declined at Bank 3, succeeded on retry at Bank 4.
                let (req2, slots2) = rig.admit(1, 6);
                assert_eq!(req2.offset, OFFSET + first_len as u64);
                serve(&rig, 5, &req1, &slots1, 5..BANKS, &gate);
                rig.agent.finish(0, 0, false, None);
                for group in 0..2 {
                    let first = group * GROUP;
                    let end = (group + 1) * GROUP;
                    rig.land_read(6, &req2, &slots2, first as u64..end as u64);
                    rig.ready(1, end as u64);
                    gate.until(BANKS + group + 1);
                }
                rig.agent.finish(1, 0, false, None);
            },
            || read(io, &cache, 5, HANDLE, OFFSET, first_len, banks(first_len)),
        )
    });
    assert_eq!(code, 0);
    // Declined at Bank 3 (4 published), retried and succeeded at Bank 4
    // (5 published), then checked again at Bank 0 of the promoted 2-bank READ 6.
    assert_eq!(*cache.stage_attempts.borrow(), vec![4, 5, 9]);
    assert_eq!(cache.published.borrow().len(), BANKS + 2);
    assert_eq!(rig.out(), (BANKS + 2) * GROUP);

    // 3. Single-bank (48-cell) read never attempts to stage a successor.
    let rig = Rig::new(SLOTS);
    let gate = Gate::new();
    let cache = StageTracker {
        rig: &rig,
        gate: &gate,
        next: RefCell::new(Some(StagedRange {
            id: 6,
            handle: HANDLE,
            offset: OFFSET + BANK as u64,
            length: BANK as u64,
            banks: [10, 0, 0, 0, 0, 0, 0, 0],
            bank_count: 1,
        })),
        min_published: 0,
        stage_attempts: RefCell::default(),
        published: RefCell::default(),
    };
    let code = rig.lend(|io| {
        play(
            || {
                let (req1, slots1) = rig.admit(0, 5);
                serve(&rig, 5, &req1, &slots1, 0..1, &gate);
                rig.agent.finish(0, 0, false, None);
            },
            || read(io, &cache, 5, HANDLE, OFFSET, BANK, banks(BANK)),
        )
    });
    assert_eq!(code, 0);
    assert!(cache.stage_attempts.borrow().is_empty());
    assert_eq!(rig.agent.pop(), Ok(None));
    assert_eq!(rig.out(), GROUP);
}
