//! The server's reads over cells against a scripted client, on the rig of
//! the lane's own tests (server_tests.rs): the lane is one end of a made-up
//! wire and the client a second link on the other, and one thread runs
//! both. The client's readers, one per request, act once per turn of the
//! lane: each takes the cells of its request that landed, holds each to
//! the request it sent (cell.rs) and to the bytes of the made-up file, and
//! answers each pass with the ACK a client sends, or with the one a test
//! scripted. A reader after the first opens its request while the one
//! before it is in flight, as a client sends a batch's successor. The files
//! are descriptors no file has, whose preads a hook answers
//! (file_hooks.rs); the wire's tap sees every cell the lane sends, and
//! damages the payloads a test names.
use super::*;
use crate::{
    cells::{
        lane::{Need, Trigger},
        server::{
            SLOTS, STEPS, Step,
            tests::{
                CHANNEL, IDLE, Lent, REAL, Rig, Running, STALL, When, World, connected, lands, on,
                opens, received, release, script, sends, takes, until, world,
            },
        },
    },
    file_hooks::{self, Call},
    frame,
    ibv::fake::Fate,
    queue::Stop,
    read::BatchEntry,
    read_advice,
};
use errno::{Errno, set_errno};
use std::{
    cell::{Cell, RefCell},
    collections::VecDeque,
    slice,
    sync::{
        Arc, LazyLock, Mutex, PoisonError,
        atomic::{AtomicBool, AtomicI32, AtomicUsize, Ordering},
        mpsc,
    },
    thread::{self, ThreadId},
    time::Duration,
};

const DATA: u32 = protocol::TLShareCellKindData;
const FINAL: u32 = protocol::TLShareCellKindFinal;
const CHECKED: u32 = protocol::TLShareCellPayloadChecked as u32;
const REFUSED: u32 = protocol::TLShareCellRefused as u32;
const BAD: u32 = libc::EBADMSG as u32;
const CANCELLED: u32 = libc::ECANCELED as u32;
const SENDS: u64 = protocol::TLShareCellSendDepth as u64;
const STRIPE: u64 = protocol::TLShareReadStripeBytes as u64;
const MIB: u64 = PART_BYTES as u64;
/// The cells of one window pass of a READ (24 MiB, 384 cells).
const WINDOW: u64 = protocol::TLRangeWindowMessages as u64 * PART as u64;
/// The cells of a full 12-entry BATCH (12 MiB, 192 cells).
const BATCH_MAX: u64 = protocol::TLShareReadBatchMaximum as u64 * PART as u64;
const _: () = assert!(WINDOW == 384 && BATCH_MAX == 192 && GROUP == 48 && PART == 16);
/// The first of the descriptors these tests read: no file has one, and the
/// other tests' made-up descriptors lie above them. Each fixture takes its
/// own, so tests that run side by side answer only their own preads.
const FD: c_int = 0x3000_0000;
static NEXT: AtomicI32 = AtomicI32::new(FD);
/// The devices these tests' reads are advised on: no file's st_dev, which
/// is 32 bits wide, and apart from the other tests'.
const DEVICE: u64 = 1 << 33;

/// The bytes at `position` of a made-up file. The pattern repeats every
/// 251 * 256 bytes, which no cell's length divides, so any range up to a
/// part is one slice of a run computed once.
fn patterned(position: u64, length: usize) -> &'static [u8] {
    const PERIOD: u64 = 251 * 256;
    static RUN: LazyLock<Vec<u8>> = LazyLock::new(|| {
        (0..PERIOD + MIB)
            .map(|i| (i * 37 + i / 251) as u8)
            .collect()
    });
    let at = (position % PERIOD) as usize;
    &RUN[at..at + length]
}
/// Where a descriptor's file starts in the pattern.
fn seed(fd: c_int) -> u64 {
    fd as u64 * 101
}

/// What the preads of one fixture's descriptors do, and what they did.
#[derive(Default)]
struct Reads {
    /// The preads made, and those made off the lane thread.
    count: u32,
    helped: u32,
    /// The preads that started and have not returned.
    active: u32,
    lane: Option<ThreadId>,
    /// The pread of this count fails (0: none) with this errno; errno 0
    /// reads no bytes, as at the end of a file.
    fail: u32,
    error: c_int,
    /// Each pread returns at most this many bytes (0: all it asks for).
    short: usize,
    /// The next pread is interrupted.
    interrupt: bool,
    /// The first helper pread at or after this count sets the atomic once
    /// it takes it, so a session pread can wait for a helper to enter the
    /// group, and then returns only once the test sends on the channel or
    /// drops its end, or after STALL.
    held_helper: Option<(u32, mpsc::Receiver<()>, Arc<AtomicBool>)>,
    /// Barrier waited on by every pread at or after this count (proves parallel
    /// execution across the session thread and helpers).
    barrier: Option<(u32, Arc<std::sync::Barrier>)>,
    /// The (descriptor, physical offset) of each pread that returned bytes.
    starts: Vec<(c_int, u64)>,
}
/// One pread of a fixture's descriptor. A held one waits with the fixture
/// unlocked, so the lane thread and the other helpers go on meanwhile.
fn pread(reads: &Mutex<Reads>, fd: c_int, bytes: *mut u8, count: usize, offset: u64) -> isize {
    let lock = || reads.lock().unwrap_or_else(PoisonError::into_inner);
    let (number, latch, wait_for_helper, barrier) = {
        let mut reads = lock();
        reads.count += 1;
        reads.active += 1;
        let is_helper = Some(thread::current().id()) != reads.lane;
        if is_helper {
            reads.helped += 1;
        }
        let number = reads.count;
        let mut latch = None;
        let mut wait_for_helper = None;
        if let Some((from, _, taken)) = &reads.held_helper
            && number >= *from
        {
            if is_helper {
                let (_, opens, taken) = reads.held_helper.take().unwrap();
                taken.store(true, Ordering::Release);
                latch = Some(opens);
            } else {
                wait_for_helper = Some(Arc::clone(taken));
            }
        }
        let barrier = reads
            .barrier
            .as_ref()
            .filter(|(from, _)| number >= *from)
            .map(|(_, b)| Arc::clone(b));
        (number, latch, wait_for_helper, barrier)
    };
    if let Some(taken) = wait_for_helper {
        let deadline = Instant::now() + STALL;
        while !taken.load(Ordering::Acquire) {
            if Instant::now() >= deadline {
                // No helper took a part: the test's own wait for one fails.
                // This pread and those after it go on, so that the read
                // ends and the test reports it: a pread cannot fail by
                // unwinding.
                lock().held_helper = None;
                break;
            }
            thread::sleep(Duration::from_micros(100));
        }
    }
    if let Some(barrier) = barrier {
        barrier.wait();
    }
    if let Some(latch) = latch {
        // Sent, or dropped by a test that fails. A read that ends without
        // the part waits for it, so the part returns after STALL at most.
        let _ = latch.recv_timeout(STALL);
    }
    let mut reads = lock();
    reads.active -= 1;
    if std::mem::take(&mut reads.interrupt) {
        set_errno(Errno(libc::EINTR));
        return -1;
    }
    if number == reads.fail {
        set_errno(Errno(reads.error));
        return if reads.error == 0 { 0 } else { -1 };
    }
    let n = if reads.short == 0 {
        count
    } else {
        count.min(reads.short)
    };
    // SAFETY: the engine lends an exclusive staging range of `count` bytes.
    unsafe { slice::from_raw_parts_mut(bytes, n) }.copy_from_slice(patterned(offset + seed(fd), n));
    reads.starts.push((fd, offset));
    n as isize
}

/// What the wire's tap saw of the lane's cells, and what it does to them.
#[derive(Default)]
struct Watch {
    /// Cells whose padding was not zero.
    unclean: u32,
    /// The DATA cells the lane sent.
    data: u64,
    /// For each entry in turn, one payload byte of the next checked DATA
    /// cell at or after this sequence changes on the wire.
    damage: VecDeque<u64>,
    /// The sequences of the cells it damaged.
    damaged: Vec<u64>,
    /// The DATA cell of this request and sequence waits on the wire, with
    /// every cell the lane sends after it, until the test releases the
    /// wire (`Wire::release`).
    hold: Option<(u64, u64)>,
}

/// One finished transaction as Host::finished reported it.
struct Record {
    id: u64,
    batch: bool,
    messages: u64,
    bytes: u64,
    error: c_int,
    stage: &'static str,
    phases: ServerReadPhases,
}

/// The scripted client's side of one read request.
struct Reader {
    id: u64,
    request: cell::Request,
    lanes: u32,
    lane: u32,
    /// The request's cells, and the pass being received: the next cell and
    /// the pass's end.
    cells: u64,
    next: u64,
    end: u64,
    /// The (next, status) of the ACKs it sends in place of its own, one
    /// per pass in order; then its own.
    answers: VecDeque<(u64, u32)>,
    /// The turns of the lane a complete pass waits for its ACK, and how
    /// many the current one has waited.
    delay: u32,
    waited: u32,
    /// It sends no ACK.
    mute: bool,
    /// The client sent its REQUEST. A reader after the first sends it once
    /// every reader before it sent its own, at most one of them is still
    /// in flight, and that one has landed `after` cells.
    opened: bool,
    after: u64,
    /// It answers a complete pass before the readers ahead of it are done.
    /// A client acknowledges its requests in order.
    eager: bool,
    /// The first cell of the pass whose payload failed its check.
    bad: Option<u64>,
    /// It gives the request up once this many of its cells landed: it
    /// sends the CANCEL, and then no ACK.
    cancel: Option<u64>,
    cancelled: bool,
    done: bool,
    /// Every DATA cell's sequence, as they landed, the ACKs sent, and the
    /// FINALs that landed.
    sequences: Vec<u64>,
    acks: Vec<(u64, u32)>,
    finals: Vec<cell::Header>,
}
/// What the client saw or sent of one request, for the order across
/// requests.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Saw {
    /// It sent the REQUEST.
    Request,
    /// The DATA cell of this sequence landed.
    Data(u64),
    /// The FINAL with this status landed.
    Final(u32),
    /// It sent the ACK for this cell with this status.
    Ack(u64, u32),
    /// It sent the CANCEL.
    Cancel,
}
thread_local! {
    /// The readers of the requests the client opens, in that order.
    static READERS: RefCell<Vec<Reader>> = const { RefCell::new(Vec::new()) };
    /// Every cell the readers saw or sent since the last serve() began, as
    /// (request, what), in order.
    static TRACE: RefCell<Vec<(u64, Saw)>> = const { RefCell::new(Vec::new()) };
}
fn saw(id: u64, what: Saw) {
    TRACE.with_borrow_mut(|trace| trace.push((id, what)));
}
/// Where the trace has `what` of request `id` first.
fn at(id: u64, what: Saw) -> usize {
    TRACE.with_borrow(|trace| {
        trace
            .iter()
            .position(|&entry| entry == (id, what))
            .unwrap_or_else(|| panic!("{id} {what:?} in {trace:?}"))
    })
}
impl Reader {
    fn batch(&self) -> bool {
        self.request.operation == protocol::TLShareCellOperationBatch
    }
    /// Where the pass from `start` ends: a batch is one pass.
    fn pass(&self, start: u64) -> u64 {
        if self.batch() {
            self.cells
        } else {
            self.cells.min(start + WINDOW)
        }
    }
    /// The cell a retry over a bad cell starts at: the first cell of its
    /// batch entry, or of its 3 MiB group of a READ.
    fn boundary(&self, bad: u64) -> u64 {
        if !self.batch() {
            return bad / GROUP as u64 * GROUP as u64;
        }
        let entries = self.request.entries();
        let (entry, ..) = cell::batch_cell(entries, bad).unwrap();
        entries[..entry]
            .iter()
            .map(|entry| cell::cells(u64::from(entry.length)))
            .sum()
    }
    /// One cell that landed: a DATA cell is the next one of the pass, where
    /// the request puts it, with the file's bytes.
    fn land(&mut self, header: cell::Header, payload: &[u8]) {
        assert_eq!((header.channel, header.request), (CHANNEL, self.id));
        assert!(self.opened, "a cell of a request the client did not send");
        if header.kind == FINAL {
            // A read's FINAL is its refusal: the request is over.
            saw(self.id, Saw::Final(header.status));
            self.finals.push(header);
            self.done = true;
            return;
        }
        assert_eq!(header.kind, DATA);
        saw(self.id, Saw::Data(header.sequence));
        assert_eq!(header.sequence, self.next, "cells leave in order");
        assert!(self.next < self.end, "a cell past the pass before its ACK");
        let (fd, offset, bytes) = if self.batch() {
            let entries = self.request.entries();
            let (entry, offset, bytes) = cell::batch_cell(entries, header.sequence).unwrap();
            (entries[entry].handle as c_int, offset, bytes)
        } else {
            let r = &self.request;
            let (offset, bytes) = cell::read_cell(r.offset, r.length, header.sequence).unwrap();
            (r.handle as c_int, offset, bytes)
        };
        assert_eq!((header.offset, header.payload), (offset, bytes));
        assert_eq!(
            header.flags & CHECKED != 0,
            frame::required(self.id, header.sequence, bytes)
        );
        if header.intact(payload, crc::checksum) {
            self.holds(fd, offset, payload);
        } else if self.bad.is_none() {
            self.bad = Some(header.sequence);
        }
        self.sequences.push(header.sequence);
        self.next += 1;
    }
    /// `payload` is what the lane-local file of `fd` holds at `logical`. A
    /// stripe's bytes are contiguous in the file.
    fn holds(&self, fd: c_int, logical: u64, payload: &[u8]) {
        let mut checked = 0;
        while checked < payload.len() {
            let position = logical + checked as u64;
            let (physical, run) = if self.lanes > 1 {
                (
                    (position / STRIPE * u64::from(self.lanes) + u64::from(self.lane)) * STRIPE
                        + position % STRIPE,
                    (STRIPE - position % STRIPE) as usize,
                )
            } else {
                (position, payload.len())
            };
            let run = run.min(payload.len() - checked);
            assert!(payload[checked..checked + run] == *patterned(physical + seed(fd), run));
            checked += run;
        }
    }
    /// Gives the request up once the cells it waits for landed.
    fn abandon(&mut self) {
        let due = self
            .cancel
            .is_some_and(|after| self.sequences.len() as u64 >= after);
        if due && !self.done && !std::mem::replace(&mut self.cancelled, true) {
            saw(self.id, Saw::Cancel);
            sends(|c| c.cancel(self.id));
        }
    }
    /// Sends the ACK of a complete pass: the scripted one, or the retry
    /// over the pass's first bad cell, or the success.
    fn answer(&mut self) {
        if self.done || self.mute || self.cancelled || self.next != self.end {
            return;
        }
        if self.waited < self.delay {
            self.waited += 1;
            return;
        }
        self.waited = 0;
        let own = match self.bad.take() {
            Some(bad) => (self.boundary(bad), BAD),
            None => (self.end, 0),
        };
        let (next, status) = self.answers.pop_front().unwrap_or(own);
        self.acks.push((next, status));
        saw(self.id, Saw::Ack(next, status));
        sends(|c| c.ack(self.id, next, status));
        if status != 0 {
            self.next = next;
            self.end = self.pass(next);
        } else if next == self.end && next < self.cells {
            self.end = self.pass(next);
        } else {
            self.done = true;
        }
    }
}
/// The client's act at each turn of the lane, while readers are set: each
/// cell that landed goes to its request's reader, the requests that are
/// due are opened, and the complete passes are answered, in the order of
/// the requests.
fn pump() {
    let more = READERS.with_borrow_mut(|readers| {
        if readers.is_empty() {
            return false;
        }
        for (header, payload) in received() {
            let reader = readers.iter_mut().find(|r| r.id == header.request);
            reader
                .expect("a cell of a request the client has")
                .land(header, &payload);
        }
        for index in 1..readers.len() {
            let (before, rest) = readers.split_at_mut(index);
            let live: Vec<_> = before.iter().filter(|reader| !reader.done).collect();
            let due = before.iter().all(|reader| reader.opened)
                && match live[..] {
                    [] => true,
                    [one] => one.sequences.len() as u64 >= rest[0].after,
                    _ => false,
                };
            if due && !std::mem::replace(&mut rest[0].opened, true) {
                saw(rest[0].id, Saw::Request);
                sends(|c| c.request(rest[0].id, &rest[0].request));
            }
        }
        for reader in readers.iter_mut().filter(|reader| reader.opened) {
            reader.abandon();
        }
        for index in 0..readers.len() {
            let (before, rest) = readers.split_at_mut(index);
            let reader = &mut rest[0];
            if reader.opened && (reader.eager || before.iter().all(|reader| reader.done)) {
                reader.answer();
            }
        }
        true
    });
    if more {
        script(When::Turn(0), pump);
    }
}
/// Runs `act` once, at the first turn of the lane at which `ready` holds:
/// for a read that helpers move along on threads of their own, so that no
/// count of the lane's turns says how far it got. If `ready` still fails
/// after STALL, `act` runs all the same, so the read ends instead of
/// hanging, and the flag this returns is set.
fn once(ready: impl Fn() -> bool + 'static, act: impl FnOnce() + 'static) -> Rc<Cell<bool>> {
    fn turn(
        ready: Box<dyn Fn() -> bool>,
        act: Box<dyn FnOnce()>,
        deadline: Instant,
        late: Rc<Cell<bool>>,
    ) {
        script(When::Turn(0), move || {
            if ready() {
                act();
            } else if Instant::now() < deadline {
                turn(ready, act, deadline, late);
            } else {
                late.set(true);
                act();
            }
        });
    }
    let late = Rc::new(Cell::new(false));
    let deadline = Instant::now() + STALL;
    turn(Box::new(ready), Box::new(act), deadline, Rc::clone(&late));
    late
}

/// A READ of `length` bytes at `offset` of the file of `fd`.
fn read_of(fd: c_int, offset: u64, length: u64) -> cell::Request {
    cell::Request {
        operation: protocol::TLShareCellOperationRead,
        handle: fd as u64,
        offset,
        length,
        ..cell::Request::default()
    }
}
/// A BATCH of one entry per (descriptor, offset, length).
fn batch_of(ranges: &[(c_int, u64, u32)]) -> cell::Request {
    let mut entries = [protocol::ReadBatchEntry::default(); 12];
    for (entry, &(fd, offset, length)) in entries.iter_mut().zip(ranges) {
        *entry = protocol::ReadBatchEntry {
            handle: fd as u64,
            offset,
            length,
        };
    }
    cell::Request {
        operation: protocol::TLShareCellOperationBatch,
        count: ranges.len() as u32,
        entries,
        ..cell::Request::default()
    }
}
/// The cells a request takes.
fn cells_of(request: &cell::Request) -> u64 {
    if request.operation == protocol::TLShareCellOperationBatch {
        request
            .entries()
            .iter()
            .map(|entry| cell::cells(u64::from(entry.length)))
            .sum()
    } else {
        cell::cells(request.length)
    }
}

/// One lane's files, staging and settings, and what its reads reported.
struct Fixture {
    /// The first of its descriptors.
    fd: c_int,
    reads: Arc<Mutex<Reads>>,
    watch: Arc<Mutex<Watch>>,
    staging: Vec<u8>,
    stop: AtomicI32,
    lanes: u32,
    lane: u32,
    helpers: u32,
    device: Option<u64>,
    /// How long before serve() the idle lane took the request.
    preflight: Duration,
    /// The errno the server's checks refuse a second request with, by its
    /// ID; any other is admitted. The checks take this long on the lane's
    /// clock.
    refusals: Vec<(u64, c_int)>,
    checks: f64,
    /// What a check of read admission finds, once a second request is to
    /// become the first.
    admission: bool,
    /// The second requests the engine had checked, and its checks of read
    /// admission.
    admits: Vec<u64>,
    rechecks: Cell<u32>,
    records: Vec<Record>,
    _hook: file_hooks::Installed,
}
impl Host for Fixture {
    fn admit(&mut self, id: u64, request: &cell::Request) -> Result<Tx, c_int> {
        self.admits.push(id);
        world(|w| w.now += self.checks);
        match self.refusals.iter().find(|refusal| refusal.0 == id) {
            Some(&(_, status)) => Err(status),
            None => Ok(self.tx(id, request)),
        }
    }
    fn admitted(&self) -> bool {
        self.rechecks.set(self.rechecks.get() + 1);
        self.admission
    }
    fn finished(&mut self, outcome: &Finished<'_>) {
        let (error, stage) = outcome
            .failure
            .map_or((0, ""), |(error, stage)| (error, stage.to_str().unwrap()));
        self.records.push(Record {
            id: outcome.id,
            batch: outcome.batch,
            messages: outcome.messages,
            bytes: outcome.bytes,
            error,
            stage,
            phases: outcome.phases.clone(),
        });
    }
}
impl Fixture {
    /// A fixture on the rig's wire, whose tap it sets: every cell the lane
    /// sends is watched from here on.
    fn new(rig: &Rig) -> Self {
        let fd = NEXT.fetch_add(16, Ordering::Relaxed);
        let reads = Arc::new(Mutex::new(Reads {
            lane: Some(thread::current().id()),
            error: libc::EIO,
            ..Reads::default()
        }));
        let hooked = Arc::clone(&reads);
        let hook = file_hooks::install(move |call| match *call {
            Call::Read {
                fd: of,
                bytes,
                count,
                offset,
            } if (fd..fd + 16).contains(&of) => Some(pread(&hooked, of, bytes, count, offset)),
            _ => None,
        });
        let fixture = Self {
            fd,
            reads,
            watch: Arc::default(),
            staging: vec![0; DEPTH * PART_BYTES],
            stop: AtomicI32::new(0),
            lanes: 0,
            lane: 0,
            helpers: 0,
            device: None,
            preflight: Duration::ZERO,
            refusals: Vec::new(),
            checks: 0.,
            admission: true,
            admits: Vec::new(),
            rechecks: Cell::new(0),
            records: Vec::new(),
            _hook: hook,
        };
        fixture.watches(rig);
        fixture
    }
    /// Sets the wire's tap: it counts the lane's DATA cells, holds each
    /// cell's padding to zero and damages the payloads the watch names.
    fn watches(&self, rig: &Rig) {
        let watch = Arc::clone(&self.watch);
        rig.wire.tap(move |end, bytes| {
            if end != 1 {
                return Fate::Deliver;
            }
            let word = |at: usize| u32::from_be_bytes(bytes[at..at + 4].try_into().unwrap());
            let (kind, payload, flags) = (word(8), word(40) as usize, word(44));
            let request = u64::from_be_bytes(bytes[16..24].try_into().unwrap());
            let sequence = u64::from_be_bytes(bytes[24..32].try_into().unwrap());
            let mut watch = watch.lock().unwrap_or_else(PoisonError::into_inner);
            if bytes[HEADER + payload..].iter().any(|&byte| byte != 0) {
                watch.unclean += 1;
            }
            if kind == DATA {
                watch.data += 1;
                if flags & CHECKED != 0
                    && watch.damage.front().is_some_and(|&from| sequence >= from)
                {
                    watch.damage.pop_front();
                    watch.damaged.push(sequence);
                    bytes[HEADER + payload / 2] ^= 0x40;
                }
                if watch.hold == Some((request, sequence)) {
                    return Fate::Hold;
                }
            }
            Fate::Deliver
        });
    }
    fn reads<R>(&self, call: impl FnOnce(&mut Reads) -> R) -> R {
        call(&mut self.reads.lock().unwrap_or_else(PoisonError::into_inner))
    }
    fn watch<R>(&self, call: impl FnOnce(&mut Watch) -> R) -> R {
        call(&mut self.watch.lock().unwrap_or_else(PoisonError::into_inner))
    }
    /// The lane's read context: the fixture's staging beside the rig's
    /// slab.
    fn context(&mut self, rig: &Rig) -> ReadContext {
        ReadContext {
            stop: Stop {
                own: &self.stop,
                process: ptr::null(),
            },
            slab: rig.context.slab,
            slab_bytes: rig.context.slab_bytes,
            staging: self.staging.as_mut_ptr(),
            staging_bytes: self.staging.len(),
            lanes: self.lanes,
            lane: self.lane,
        }
    }
    /// The transaction the server's checks make of `request`.
    fn tx(&self, id: u64, request: &cell::Request) -> Tx {
        let entries: Vec<_> = request
            .entries()
            .iter()
            .map(|entry| BatchEntry {
                descriptor: entry.handle as c_int,
                offset: entry.offset,
                length: entry.length,
            })
            .collect();
        Tx {
            id,
            descriptor: if entries.is_empty() {
                request.handle as c_int
            } else {
                -1
            },
            offset: request.offset,
            length: request.length,
            entries,
            device: self.device,
            _fds: Vec::new(),
        }
    }
    /// A reader of `request`, which the client opens as `id`.
    fn reader(&self, id: u64, request: &cell::Request) -> Reader {
        let cells = cells_of(request);
        let mut reader = Reader {
            id,
            request: *request,
            lanes: self.lanes,
            lane: self.lane,
            cells,
            next: 0,
            end: 0,
            answers: VecDeque::new(),
            delay: 0,
            waited: 0,
            mute: false,
            opened: false,
            after: 0,
            eager: false,
            bad: None,
            cancel: None,
            cancelled: false,
            done: false,
            sequences: Vec::new(),
            acks: Vec::new(),
            finals: Vec::new(),
        };
        reader.end = reader.pass(0);
        reader
    }
    /// The client opens the reader's request, the lane takes it, and the
    /// engine serves the transaction `tx` against the reader: serve()'s
    /// result, and the reader as the lane left it.
    fn serves(
        &mut self,
        lane: &mut Lane<'_>,
        rig: &Rig,
        reader: Reader,
        tx: Tx,
    ) -> (Result<(), c_int>, Reader) {
        opens(lane, reader.id, &reader.request);
        self.answers(lane, rig, reader, tx)
    }
    /// As serves(), for a request the lane already took.
    fn answers(
        &mut self,
        lane: &mut Lane<'_>,
        rig: &Rig,
        mut reader: Reader,
        tx: Tx,
    ) -> (Result<(), c_int>, Reader) {
        reader.opened = true;
        let (result, mut readers) = self.drives(lane, rig, vec![reader], tx);
        (result, readers.pop().unwrap())
    }
    /// The engine serves `tx`, the transaction of the first reader's
    /// request, which the lane took, against the readers: serve()'s result,
    /// and the readers as the lane left them.
    fn drives(
        &mut self,
        lane: &mut Lane<'_>,
        rig: &Rig,
        readers: Vec<Reader>,
        tx: Tx,
    ) -> (Result<(), c_int>, Vec<Reader>) {
        TRACE.take();
        READERS.set(readers);
        script(When::Turn(0), pump);
        let context = self.context(rig);
        let taken = Instant::now() - self.preflight;
        // SAFETY: the fixture's staging is live and apart from the rig's
        // slab, which the lane's pool cuts; one thread runs the lane.
        let result = unsafe { serve(&context, lane, tx, taken, self.helpers, self) };
        (result, READERS.take())
    }
    /// The client opens the first reader's request, the lane takes it, and
    /// the engine serves it and the requests the later readers open behind
    /// it, each checked as the fixture's host checks it.
    fn chains(
        &mut self,
        lane: &mut Lane<'_>,
        rig: &Rig,
        mut readers: Vec<Reader>,
    ) -> (Result<(), c_int>, Vec<Reader>) {
        let first = &mut readers[0];
        opens(lane, first.id, &first.request);
        first.opened = true;
        let tx = self.tx(first.id, &first.request);
        self.drives(lane, rig, readers, tx)
    }
    /// The (ID, error) of each transaction reported, in order.
    fn reported(&self) -> Vec<(u64, c_int)> {
        self.records.iter().map(|r| (r.id, r.error)).collect()
    }
    /// Serves `request` as `id` to a client that reads it as one does.
    fn run(
        &mut self,
        lane: &mut Lane<'_>,
        rig: &Rig,
        id: u64,
        request: &cell::Request,
    ) -> (Result<(), c_int>, Reader) {
        let (reader, tx) = (self.reader(id, request), self.tx(id, request));
        self.serves(lane, rig, reader, tx)
    }
    /// The error and stage of the one transaction reported since the last
    /// call, with serve()'s result checked against it.
    fn outcome(&mut self, result: Result<(), c_int>) -> (c_int, &'static str) {
        assert_eq!(self.records.len(), 1);
        let record = self.records.pop().unwrap();
        assert_eq!(result.err().unwrap_or(0), record.error);
        (record.error, record.stage)
    }
    /// No pread of the fixture's outlives the reads served so far: none
    /// runs now, and none starts once every helper those reads dispatched
    /// returned. A helper holds its fill's notifier, and so the lane's
    /// channel, until it returns (`Lane::holders`): the lane is back to
    /// `holders`, what it had before the reads, once every helper did.
    fn settled(&self, lane: &Lane<'_>, holders: usize) {
        let count = self.reads(|r| {
            assert_eq!(r.active, 0, "a pread outlived its read");
            r.count
        });
        until("every helper of the reads returned", || {
            lane.holders() == holders
        });
        let (now, active) = self.reads(|r| (r.count, r.active));
        assert_eq!((now, active), (count, 0), "a pread started after its read");
    }
}
/// The sequences of the passes [start, end), in order.
fn passes(ranges: &[(u64, u64)]) -> Vec<u64> {
    ranges.iter().flat_map(|&(start, end)| start..end).collect()
}
/// A fixture's read of 50 parts less a few bytes: three windows' worth of
/// cells (800 cells) in two full passes of 384 and a short one of 32.
fn long_read(f: &Fixture) -> cell::Request {
    read_of(f.fd, 17, 50 * MIB - 137)
}
/// A batch of twelve entries of every kind of length: 77 cells.
fn mixed_batch(f: &Fixture) -> cell::Request {
    let lengths = [
        17,
        4096,
        65536,
        65537,
        MIB as u32,
        MIB as u32 - 1,
        1,
        3 * 65536 + 5,
        MIB as u32,
        65535,
        MIB as u32,
        2 * 65536,
    ];
    let ranges: Vec<_> = lengths
        .iter()
        .enumerate()
        .map(|(index, &length)| {
            let fd = f.fd + (index % 3) as c_int;
            (fd, STRIPE - 11 + index as u64 * 8191, length)
        })
        .collect();
    batch_of(&ranges)
}
/// The first cell of each entry of a batch, then its cell count.
fn firsts(request: &cell::Request) -> Vec<u64> {
    let mut firsts = vec![0];
    for entry in request.entries() {
        firsts.push(firsts.last().unwrap() + cell::cells(u64::from(entry.length)));
    }
    firsts
}

/// A batch's entries leave in order, each from a new cell, with one
/// sequence across the batch, and the batch ends at the client's ACK for
/// all of its cells: each entry is read once, and every slot is back.
#[test]
fn a_batch_sends_each_entry_from_a_new_cell_and_ends_at_its_ack() {
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let request = mixed_batch(&f);
        let cells = cells_of(&request);
        assert_eq!(cells, 1 + 1 + 1 + 2 + 16 + 16 + 1 + 4 + 16 + 1 + 16 + 2);
        let (result, reader) = f.run(lane, rig, 7, &request);
        assert_eq!(result, Ok(()));
        assert_eq!(reader.sequences, passes(&[(0, cells)]));
        assert_eq!(reader.acks, [(cells, 0)]);
        assert!(reader.finals.is_empty() && !lane.open(7));
        let record = &f.records[0];
        let bytes: u64 = request.entries().iter().map(|e| u64::from(e.length)).sum();
        assert_eq!(
            (record.id, record.batch, record.messages, record.bytes),
            (7, true, 12, bytes)
        );
        assert_eq!((record.error, record.stage), (0, ""));
        assert_eq!(f.reads(|r| r.count), 12);
        assert_eq!(f.watch(|w| (w.data, w.unclean)), (cells, 0));
        assert_eq!(lane.pool().free(), IDLE);
        // The largest batch: twelve entries of a full part each, 192 cells.
        let ranges: Vec<_> = (0..12)
            .map(|i| (f.fd + 1, i * MIB + 5, MIB as u32))
            .collect();
        let (result, reader) = f.run(lane, rig, 8, &batch_of(&ranges));
        assert_eq!(result, Ok(()));
        assert_eq!(reader.sequences, passes(&[(0, BATCH_MAX)]));
        assert_eq!(reader.acks, [(BATCH_MAX, 0)]);
        assert_eq!((f.reads(|r| r.count), lane.pool().free()), (24, IDLE));
        // One entry of one byte is one cell.
        let (result, reader) = f.run(lane, rig, 9, &batch_of(&[(f.fd, 3, 1)]));
        assert_eq!((result, &reader.acks[..]), (Ok(()), &[(1, 0)][..]));
    });
}

/// A READ leaves in windows of 384 cells (24 MiB), and the next window waits
/// for the ACK of the one before: the reader fails a cell that lands past a
/// pass it has not acknowledged. Each part is read once, the first group
/// of a next window, prepared ahead of the ACK, included.
#[test]
fn a_read_sends_windows_of_384_cells_and_waits_for_each_ack() {
    let lengths = [
        1,
        65536,
        65537,
        MIB,
        MIB + 1,
        3 * MIB,
        12 * MIB,
        24 * MIB - 137,
        24 * MIB,
        24 * MIB + 1,
        37 * MIB + 5,
        50 * MIB - 137,
    ];
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        for (index, length) in lengths.into_iter().enumerate() {
            let id = 7 + index as u64;
            let request = read_of(f.fd, 17 + index as u64 * 4099, length);
            let cells = cell::cells(length);
            let mut reader = f.reader(id, &request);
            // Every other read's client is slow to acknowledge.
            reader.delay = 5 * (index as u32 % 2);
            let tx = f.tx(id, &request);
            let (result, reader) = f.serves(lane, rig, reader, tx);
            assert_eq!(result, Ok(()), "{length}");
            assert_eq!(reader.sequences, passes(&[(0, cells)]));
            let acks: Vec<_> = (1..=cells.div_ceil(WINDOW))
                .map(|window| (cells.min(window * WINDOW), 0))
                .collect();
            assert_eq!(reader.acks, acks, "{length}");
            let record = f.records.pop().unwrap();
            let parts = length.div_ceil(MIB);
            assert_eq!(
                (record.id, record.batch, record.messages, record.bytes),
                (id, false, parts, length)
            );
            assert_eq!((record.error, record.stage), (0, ""));
            assert_eq!(u64::from(f.reads(|r| std::mem::take(&mut r.count))), parts);
            assert_eq!(lane.pool().free(), IDLE);
        }
        assert_eq!(f.watch(|w| w.unclean), 0);
    });
}

/// A striped lane reads its own stripes of the file: every cell holds the
/// bytes of its lane-local range, across stripe boundaries, whatever a
/// pread returns short and however often one is interrupted.
#[test]
fn striped_and_short_preads_fill_the_same_cells() {
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        (f.lanes, f.lane) = (4, 3);
        f.reads(|r| (r.short, r.interrupt) = (65535, true));
        let request = read_of(f.fd, STRIPE - 137, 5 * MIB + 57);
        let (result, reader) = f.run(lane, rig, 7, &request);
        assert_eq!(result, Ok(()));
        assert_eq!(reader.sequences, passes(&[(0, 81)]));
        // Five whole parts, each in pieces under a cell.
        assert!(f.reads(|r| r.count) > 5 * 16);
        let request = mixed_batch(&f);
        let (result, reader) = f.run(lane, rig, 8, &request);
        assert_eq!(result, Ok(()));
        assert_eq!(reader.sequences, passes(&[(0, cells_of(&request))]));
        assert_eq!(f.watch(|w| w.unclean), 0);
    });
}

/// A retry ACK names the first cell to send again, and the pass from
/// there reads the file again: a READ's from a 48-cell boundary, as a
/// window of its own, and a batch's from an entry's first cell.
#[test]
fn a_retry_resends_from_its_boundary_and_reads_the_file_again() {
    for boundary in [0, 48, 96, 144, 192, 336] {
        connected(0., |lane, rig| {
            let mut f = Fixture::new(rig);
            let request = long_read(&f);
            let total = cells_of(&request);
            let mut reader = f.reader(7, &request);
            reader.answers = VecDeque::from([(boundary, BAD)]);
            let tx = f.tx(7, &request);
            let (result, reader) = f.serves(lane, rig, reader, tx);
            assert_eq!(result, Ok(()), "{boundary}");
            // The retry pass is a window from the boundary, and the windows
            // after it follow from its end.
            let mut expected = vec![(0, WINDOW)];
            let mut acks = vec![(boundary, BAD)];
            let mut start = boundary;
            while start < total {
                let end = total.min(start + WINDOW);
                expected.push((start, end));
                acks.push((end, 0));
                start = end;
            }
            assert_eq!(reader.sequences, passes(&expected));
            assert_eq!(reader.acks, acks);
            // Each part from the boundary to the first window's end was
            // read for the first pass and again for the retry.
            let starts = f.reads(|r| r.starts.clone());
            let parts = request.length.div_ceil(MIB);
            let window_parts = protocol::TLRangeWindowMessages as u64;
            for part in 0..parts {
                let read = starts
                    .iter()
                    .filter(|&&start| start == (f.fd, 17 + part * MIB))
                    .count();
                let again = (boundary / 16..window_parts).contains(&part);
                assert!(read > usize::from(again), "{boundary} {part}");
            }
            assert_eq!(lane.pool().free(), IDLE);
        });
    }
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let request = mixed_batch(&f);
        let firsts = firsts(&request);
        let cells = firsts[12];
        for (index, entry) in [0, 3, 4, 11].into_iter().enumerate() {
            let id = 7 + index as u64;
            let mut reader = f.reader(id, &request);
            reader.answers = VecDeque::from([(firsts[entry], BAD)]);
            f.reads(|r| r.count = 0);
            let tx = f.tx(id, &request);
            let (result, reader) = f.serves(lane, rig, reader, tx);
            assert_eq!(result, Ok(()), "{entry}");
            assert_eq!(
                reader.sequences,
                passes(&[(0, cells), (firsts[entry], cells)])
            );
            assert_eq!(reader.acks, [(firsts[entry], BAD), (cells, 0)]);
            assert_eq!(f.reads(|r| r.count), 12 + 12 - entry as u32);
            assert_eq!(lane.pool().free(), IDLE);
        }
    });
}

/// A payload damaged on the wire fails its check at the client, whose ACK
/// asks again from the bad cell's boundary: the pass from there carries
/// the file's bytes.
#[test]
fn a_damaged_payload_is_sent_again_from_its_boundary() {
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        // A READ's full cells are checked about one time in 64: the first
        // checked cell from cell 48 on is damaged, under a request ID that
        // draws one in the first window.
        let request = long_read(&f);
        let checked =
            |id: u64| (48..WINDOW).find(|&sequence| frame::required(id, sequence, PAYLOAD as u32));
        let id = (7..).find(|&id| checked(id).is_some()).unwrap();
        let bad = checked(id).unwrap();
        f.watch(|w| w.damage.push_back(48));
        let (result, reader) = f.run(lane, rig, id, &request);
        assert_eq!(result, Ok(()));
        assert_eq!(f.watch(|w| w.damaged.clone()), [bad]);
        let total = cells_of(&request);
        let boundary = bad / 48 * 48;
        assert_eq!(reader.acks[0], (boundary, BAD));
        assert_eq!(
            reader.sequences,
            passes(&[
                (0, WINDOW),
                (boundary, boundary + WINDOW),
                (boundary + WINDOW, total)
            ])
        );
        // A batch's short cells are always checked: the last cell of entry
        // 7, three full cells and five bytes, is damaged.
        let request = mixed_batch(&f);
        let firsts = firsts(&request);
        f.watch(|w| w.damage.push_back(firsts[8] - 1));
        let (result, reader) = f.run(lane, rig, id + 1, &request);
        assert_eq!(result, Ok(()));
        assert_eq!(f.watch(|w| w.damaged.clone()), [bad, firsts[8] - 1]);
        assert_eq!(reader.acks, [(firsts[7], BAD), (firsts[12], 0)]);
        assert_eq!(
            reader.sequences,
            passes(&[(0, firsts[12]), (firsts[7], firsts[12])])
        );
        assert_eq!(lane.pool().free(), IDLE);
    });
}

/// An ACK the pass does not expect ends the lane: a retry from a cell
/// that is no boundary, or outside the pass, a success for another cell
/// than the pass's end, an ACK before the pass's cells left, and a second
/// ACK for one pass. So does a request behind a READ.
#[test]
fn an_ack_the_pass_does_not_expect_ends_the_lane() {
    type Asks = fn(&Fixture) -> cell::Request;
    let cases: [(Asks, u64, u32); 7] = [
        // A part's first cell, but no 48-cell boundary.
        (long_read, 16, BAD),
        (long_read, 47, BAD),
        // The pass's end, and a boundary past it.
        (long_read, WINDOW, BAD),
        (long_read, WINDOW + 48, BAD),
        (long_read, WINDOW - 1, 0),
        // Inside entry 4, which is 16 cells from cell 5.
        (mixed_batch, 6, BAD),
        (mixed_batch, 5, 0),
    ];
    for (request, next, status) in cases {
        connected(0., |lane, rig| {
            let mut f = Fixture::new(rig);
            let request = request(&f);
            let mut reader = f.reader(7, &request);
            reader.answers = VecDeque::from([(next, status)]);
            let tx = f.tx(7, &request);
            let (result, reader) = f.serves(lane, rig, reader, tx);
            assert_eq!(
                f.outcome(result),
                (libc::EPROTO, "read_ack_rejected"),
                "{next} {status}"
            );
            assert_eq!(reader.acks.len(), 1);
            // The pass was sent once, and nothing after its ACK.
            assert_eq!(reader.sequences.len() as u64, reader.cells.min(WINDOW));
            assert!(reader.finals.is_empty());
        });
    }
    // An ACK for a window that has not left.
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let request = long_read(&f);
        let (reader, tx) = (f.reader(7, &request), f.tx(7, &request));
        opens(lane, 7, &request);
        sends(|c| c.ack(7, WINDOW, 0));
        let (result, reader) = f.answers(lane, rig, reader, tx);
        assert_eq!(f.outcome(result), (libc::EPROTO, "read_uplink"));
        assert!(reader.sequences.is_empty());
        assert_eq!(f.reads(|r| r.count), 0);
    });
    // A BATCH that opens behind a READ is not checked (only a same-kind
    // successor READ may open behind a READ).
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let request = long_read(&f);
        let (reader, tx) = (f.reader(7, &request), f.tx(7, &request));
        opens(lane, 7, &request);
        let second = mixed_batch(&f);
        sends(|c| c.request(8, &second));
        let (result, reader) = f.answers(lane, rig, reader, tx);
        assert_eq!(f.outcome(result), (libc::EPROTO, "read_uplink"));
        assert!(reader.sequences.is_empty() && lane.open(8));
        assert!(f.admits.is_empty());
    });
    // A second ACK while the first waits for the pass's SENDs.
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let request = batch_of(&[(f.fd, 0, 4096)]);
        let (reader, tx) = (f.reader(7, &request), f.tx(7, &request));
        opens(lane, 7, &request);
        rig.hold();
        let turns = world(|w| w.turns);
        script(When::Turn(turns + 5), || {
            sends(|c| {
                c.ack(7, 0, BAD);
                c.ack(7, 0, BAD);
            })
        });
        let (result, _) = f.answers(lane, rig, reader, tx);
        assert_eq!(f.outcome(result), (libc::EPROTO, "read_uplink"));
    });
}

/// A pass's ACK that lands before the lane saw the pass's SENDs complete
/// waits for them: the read ends only once they did.
#[test]
fn an_ack_waits_for_the_sends_of_its_pass() {
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let request = batch_of(&[(f.fd, 9, 4096)]);
        let mut reader = f.reader(7, &request);
        reader.mute = true;
        opens(lane, 7, &request);
        rig.hold();
        let turns = world(|w| w.turns);
        script(When::Turn(turns + 5), || sends(|c| c.ack(7, 1, 0)));
        let wire = Arc::clone(&rig.wire);
        script(When::Turn(turns + 60), move || release(&wire));
        let tx = f.tx(7, &request);
        let (result, reader) = f.answers(lane, rig, reader, tx);
        assert_eq!(f.outcome(result), (0, ""));
        assert!(world(|w| w.turns) >= turns + 60);
        assert_eq!(reader.sequences, [0]);
        assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
    });
}

/// A request that lands behind a read's last ACK is the client's next,
/// not one beside the read: the lane closed the read at its ACK. When the
/// loop takes it while that ACK still waits for the pass's SENDs, the read
/// ends as it would have, with no check of the request, and the request
/// waits in the lane for the loop's caller.
#[test]
fn a_request_behind_the_last_ack_is_left_for_the_caller() {
    // Mismatched operations behind the first read's last ACK (BATCH behind
    // READ, READ behind BATCH, and WRITE behind either) are left for the
    // caller; same-kind READ behind READ and BATCH behind BATCH are served as
    // successors instead.
    let write_req = |fd: c_int| cell::Request {
        operation: protocol::TLShareCellOperationWrite,
        count: 1,
        handle: fd as u64,
        offset: 0,
        length: 100,
        ..cell::Request::default()
    };
    for (batch, next_kind) in [(false, 1u32), (true, 2), (false, 3), (true, 3)] {
        connected(0., |lane, rig| {
            let mut f = Fixture::new(rig);
            let request = if batch {
                batch_of(&[(f.fd, 9, 4096)])
            } else {
                read_of(f.fd, 9, 4096)
            };
            let next = match next_kind {
                1 => batch_of(&[(f.fd, 0, 100)]),
                2 => read_of(f.fd, 0, 100),
                _ => write_req(f.fd),
            };
            let mut reader = f.reader(7, &request);
            reader.mute = true;
            opens(lane, 7, &request);
            rig.hold();
            let turns = world(|w| w.turns);
            script(When::Turn(turns + 5), move || {
                sends(|c| {
                    c.ack(7, 1, 0);
                    c.request(8, &next);
                })
            });
            let wire = Arc::clone(&rig.wire);
            script(When::Turn(turns + 60), move || release(&wire));
            let tx = f.tx(7, &request);
            let (result, reader) = f.answers(lane, rig, reader, tx);
            assert_eq!(f.outcome(result), (0, ""), "{batch} {next_kind}");
            assert!(world(|w| w.turns) >= turns + 60);
            assert_eq!(reader.sequences, [0]);
            assert!(f.admits.is_empty());
            assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
            let waiting = Event::Request {
                id: 8,
                request: next,
            };
            assert_eq!(lane.poll(), Ok(Some(waiting)));
            assert!(lane.open(8) && !lane.open(7));
        });
    }
}

/// A pass may be asked for again TLShareMaximumRetries times; the retry
/// ACK after that ends the lane. Each window counts its own.
#[test]
fn the_fourth_retry_ack_of_a_pass_ends_the_lane() {
    for batch in [false, true] {
        for retries in [3, 4] {
            connected(0., |lane, rig| {
                let mut f = Fixture::new(rig);
                let request = if batch {
                    mixed_batch(&f)
                } else {
                    long_read(&f)
                };
                let mut reader = f.reader(7, &request);
                reader.answers = (0..retries).map(|_| (0, BAD)).collect();
                if !batch && retries == 3 {
                    // The second window is asked for three times more, each
                    // time from within the pass before.
                    reader.answers.extend([
                        (WINDOW, 0),
                        (WINDOW, BAD),
                        (WINDOW + 48, BAD),
                        (WINDOW + 96, BAD),
                    ]);
                }
                let tx = f.tx(7, &request);
                let (result, reader) = f.serves(lane, rig, reader, tx);
                if retries == 4 {
                    assert_eq!(f.outcome(result), (libc::EBADMSG, "read_ack_rejected"));
                    assert_eq!(reader.acks, [(0, BAD); 4]);
                    let pass = reader.cells.min(WINDOW);
                    assert_eq!(reader.sequences, passes(&[(0, pass); 4]));
                    assert!(reader.finals.is_empty());
                } else {
                    assert_eq!(f.outcome(result), (0, ""));
                    assert_eq!(reader.acks.len(), if batch { 4 } else { 8 });
                    assert_eq!(reader.acks.last(), Some(&(reader.cells, 0)));
                    assert_eq!(lane.pool().free(), IDLE);
                }
            });
        }
    }
}

/// A refused request gets one FINAL with the errno, which says Refused
/// and carries nothing, and the lane goes on to its next request.
#[test]
fn a_refusal_is_one_final_and_the_lane_goes_on() {
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        for (id, request, status) in [
            (7, long_read(&f), libc::ENOENT),
            (8, mixed_batch(&f), libc::EACCES),
        ] {
            opens(lane, id, &request);
            assert_eq!(refuse(lane, id, status), Ok(()));
            assert!(!lane.open(id));
            let cells = received();
            assert_eq!(cells.len(), 1);
            let (header, payload) = &cells[0];
            assert_eq!(
                (header.kind, header.request, header.status, header.flags),
                (FINAL, id, status as u32, REFUSED)
            );
            assert_eq!((header.sequence, header.offset, payload.len()), (0, 0, 0));
            // Its SEND completed, and its slot is back.
            assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
        }
        assert_eq!(f.reads(|r| r.count), 0);
        let request = long_read(&f);
        let (result, reader) = f.run(lane, rig, 9, &request);
        assert_eq!(result, Ok(()));
        assert_eq!(reader.acks.last(), Some(&(cells_of(&request), 0)));
        // A request that is not open has no FINAL, and neither has a
        // refusal without an errno.
        assert_eq!(
            refuse(lane, 9, libc::EIO),
            Err((libc::EINVAL, c"read_refusal_prepare"))
        );
        opens(lane, 10, &request);
        assert_eq!(
            refuse(lane, 10, 0),
            Err((libc::EINVAL, c"read_refusal_prepare"))
        );
        assert!(lane.open(10) && received().is_empty());
        // A FINAL whose SEND never completes ends with the lane's deadline.
        rig.hold();
        world(|w| w.tick = 1.);
        assert_eq!(
            refuse(lane, 10, libc::EIO),
            Err((libc::ETIMEDOUT, c"read_refusal_completion"))
        );
        release(&rig.wire);
    });
}

/// The cells the client took after `reader` did, once the lane's SENDs
/// completed: the DATA cells of the reader's request, in order from the one
/// it expected next, and how many, then the request's one FINAL, with
/// ECANCELED and nothing else.
fn cancelled_tail(lane: &mut Lane<'_>, reader: &Reader) -> u64 {
    assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
    let mut cells = received();
    let (last, payload) = cells.pop().expect("the cancelled request's FINAL");
    assert_eq!(
        (last.kind, last.request, last.status, last.flags),
        (FINAL, reader.id, CANCELLED, 0)
    );
    assert_eq!((last.sequence, last.offset, payload.len()), (0, 0, 0));
    for (index, (header, _)) in cells.iter().enumerate() {
        assert_eq!(
            (header.kind, header.request, header.sequence),
            (DATA, reader.id, reader.next + index as u64)
        );
    }
    cells.len() as u64
}

/// A stream read its client gives up in the middle of a window ends at
/// once and alone. The cells the link had posted land, and no other: the
/// lane dropped those that waited, and the loop queues none. One FINAL
/// with ECANCELED follows them. The read is reported as failed with
/// ECANCELED, the loop holds no slot, and the lane serves the next read on
/// the channel.
#[test]
fn a_cancelled_read_stops_its_pipeline_and_the_lane_goes_on() {
    for helpers in [0, 2] {
        connected(0., |lane, rig| {
            let mut f = Fixture::new(rig);
            f.helpers = helpers;
            let request = long_read(&f);
            let mut reader = f.reader(7, &request);
            reader.cancel = Some(20);
            let tx = f.tx(7, &request);
            let (result, reader) = f.serves(lane, rig, reader, tx);
            assert_eq!(result, Ok(()), "{helpers}");
            assert!(reader.cancelled && reader.acks.is_empty());
            assert!(!lane.open(7));
            let landed = reader.sequences.len() as u64 + cancelled_tail(lane, &reader);
            assert_eq!(reader.sequences, passes(&[(0, reader.next)]));
            // What had landed when the client gave up, and at most the
            // SENDs in flight then.
            assert!((20..=20 + SENDS).contains(&landed), "{landed} cells");
            assert_eq!(f.watch(|w| (w.data, w.unclean)), (landed, 0));
            let record = f.records.pop().unwrap();
            assert_eq!(
                (record.id, record.batch, record.error, record.stage),
                (7, false, libc::ECANCELED, "read_cancelled")
            );
            assert!(f.records.is_empty());
            // The loop gave back every slot it held, and the link took
            // back those of the cells it dropped.
            assert_eq!((lane.in_flight(), lane.unsent()), (0, 0));
            assert_eq!((lane.poll(), lane.pool().free()), (Ok(None), IDLE));

            let next = read_of(f.fd + 1, 3, 5 * MIB + 9);
            let (result, reader) = f.run(lane, rig, 8, &next);
            assert_eq!(result, Ok(()));
            assert_eq!(reader.sequences, passes(&[(0, 81)]));
            assert_eq!(reader.acks, [(81, 0)]);
            assert_eq!(f.reported(), [(8, 0)]);
            assert_eq!(f.watch(|w| (w.data, w.unclean)), (landed + 81, 0));
            assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
        });
    }
}

/// A request its client gave up before the lane's operation began ends
/// there, with no cell of the operation's: a read that is served, and one
/// the server's checks refuse, which has the lane's FINAL and no second.
#[test]
fn a_read_cancelled_before_it_is_served_is_not_served() {
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let request = long_read(&f);
        let taken = |lane: &mut Lane<'_>, id: u64| {
            sends(|c| {
                c.request(id, &request);
                c.cancel(id);
            });
            let event = Event::Request { id, request };
            assert_eq!(lane.poll(), Ok(Some(event)));
            assert!(!lane.open(id));
        };
        let finals = |id: u64| {
            let cells: Vec<_> = received()
                .iter()
                .map(|(h, payload)| (h.kind, h.request, h.status, h.flags, payload.len()))
                .collect();
            assert_eq!(cells, [(FINAL, id, CANCELLED, 0, 0)]);
        };
        taken(lane, 7);
        let (reader, tx) = (f.reader(7, &request), f.tx(7, &request));
        let (result, reader) = f.answers(lane, rig, reader, tx);
        assert_eq!(result, Ok(()));
        assert!(reader.sequences.is_empty());
        assert_eq!(f.outcome(Err(libc::ECANCELED)).1, "read_cancelled");
        assert_eq!(f.reads(|r| r.count), 0);
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        finals(7);

        taken(lane, 8);
        assert_eq!(refuse(lane, 8, libc::ENOENT), Ok(()));
        assert_eq!(lane.settle(lane.clock() + lane.timeout()), Ok(()));
        finals(8);
        // Each CANCEL was acted on once, and the lane is idle.
        assert_eq!((lane.poll(), lane.pool().free()), (Ok(None), IDLE));
        let (result, reader) = f.run(lane, rig, 9, &request);
        assert_eq!(result, Ok(()));
        assert_eq!(reader.acks.last(), Some(&(cells_of(&request), 0)));
    });
}

/// A part whose pread fails fails the read: the cells of the parts before
/// it are sent and their SENDs complete, then the lane ends, with no FINAL
/// and every slot back.
#[test]
fn a_failed_pread_sends_the_parts_before_it_and_ends_the_lane() {
    // (failing pread, its errno, the cells that left)
    for (fail, error, sent) in [
        (1, libc::EIO, 0),
        (2, libc::ENXIO, 16),
        (5, libc::EIO, 64),
        (12, libc::EIO, 176),
        // A file that ends early is an I/O error, never a short cell.
        (3, 0, 32),
    ] {
        connected(0., |lane, rig| {
            let mut f = Fixture::new(rig);
            f.reads(|r| (r.fail, r.error) = (fail, error));
            let ranges: Vec<_> = (0..12).map(|i| (f.fd, i * MIB + 5, MIB as u32)).collect();
            let (result, reader) = f.run(lane, rig, 7, &batch_of(&ranges));
            let expected = if error == 0 { libc::EIO } else { error };
            assert_eq!(f.outcome(result), (expected, "read_prepare"), "{fail}");
            assert_eq!(f.reads(|r| r.count), fail);
            // The cells before the failure crossed before the lane ended.
            assert_eq!((f.watch(|w| w.data), lane.in_flight()), (sent, 0));
            assert_eq!(
                received().len() as u64 + reader.sequences.len() as u64,
                sent
            );
            assert!(reader.acks.is_empty() && reader.finals.is_empty());
            assert_eq!(lane.pool().free(), IDLE);
        });
    }
    // A stop that interrupts a pread fails the part; without a stop the
    // pread is made again.
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        f.reads(|r| r.interrupt = true);
        f.stop.store(1, Ordering::SeqCst);
        let request = long_read(&f);
        let (result, reader) = f.run(lane, rig, 7, &request);
        assert_eq!(f.outcome(result), (libc::EINTR, "read_prepare"));
        assert!(reader.sequences.is_empty());
        assert_eq!(lane.pool().free(), IDLE);
    });
}

/// The first group of a READ's next window is read ahead of the window's
/// ACK. Its failure shows only when the window advances to it, and a
/// retry of the window discards it.
#[test]
fn a_failed_next_window_group_fails_only_once_it_is_needed() {
    // Part 24's pread, the twenty-fifth, fails during the first window.
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        f.reads(|r| r.fail = 25);
        let request = long_read(&f);
        let (result, reader) = f.run(lane, rig, 7, &request);
        assert_eq!(f.outcome(result), (libc::EIO, "read_prepare"));
        assert_eq!(reader.acks, [(WINDOW, 0)]);
        assert_eq!(reader.sequences, passes(&[(0, WINDOW)]));
        assert_eq!(lane.pool().free(), IDLE);
    });
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        f.reads(|r| r.fail = 25);
        let request = long_read(&f);
        let total = cells_of(&request);
        let mut reader = f.reader(7, &request);
        reader.answers = VecDeque::from([(144, BAD)]);
        let tx = f.tx(7, &request);
        let (result, reader) = f.serves(lane, rig, reader, tx);
        assert_eq!(f.outcome(result), (0, ""));
        assert_eq!(reader.acks, [(144, BAD), (144 + WINDOW, 0), (total, 0)]);
        assert_eq!(lane.pool().free(), IDLE);
    });
}

/// A stop, a closed channel and a deadline end a read that waits: for its
/// SENDs, which never complete on a held wire, or for the ACK of a pass
/// the client never answers. The lane checks once per CHECK_POLLS turns
/// that bring nothing. The lane is told to end once the read waits: once
/// it queued three groups on a held wire, or once the client has the
/// whole pass on an open one.
#[test]
fn a_waiting_read_ends_with_the_lane_or_its_deadline() {
    // (SENDs held, helpers, what ends the wait)
    for held in [true, false] {
        let stage = if held {
            "read_send_completion"
        } else {
            "read_uplink"
        };
        for helpers in [0, 2] {
            for (end, expected) in [
                (0, libc::EINTR),
                (1, libc::ECONNRESET),
                (2, libc::ETIMEDOUT),
            ] {
                connected(0., |lane, rig| {
                    let mut f = Fixture::new(rig);
                    f.helpers = helpers;
                    let request = long_read(&f);
                    let mut reader = f.reader(7, &request);
                    reader.mute = true;
                    opens(lane, 7, &request);
                    if held {
                        rig.hold();
                    }
                    let queued = lane.probe();
                    let waits = move || match held {
                        true => queued(7).2 == Some(HELD as u64),
                        false => READERS.with_borrow(|readers| {
                            (readers.first()).is_some_and(|r| r.sequences.len() as u64 == WINDOW)
                        }),
                    };
                    let turns = world(|w| w.turns);
                    let late = once(waits, move || {
                        world(|w| match end {
                            0 => w.stopped = true,
                            1 => w.closed_at = Some((0., libc::ECONNRESET)),
                            _ => w.tick = 1.,
                        })
                    });
                    let tx = f.tx(7, &request);
                    let (result, reader) = f.answers(lane, rig, reader, tx);
                    assert!(
                        !late.get(),
                        "{held} {helpers} {end}: no wait within {STALL:?}"
                    );
                    assert_eq!(f.outcome(result), (expected, stage), "{held} {end}");
                    assert!(reader.acks.is_empty());
                    // A held wire carries nothing; an open one the window.
                    let sent = if held { 0 } else { WINDOW };
                    assert_eq!(reader.sequences.len() as u64, sent);
                    if held {
                        // The read stopped at three groups: one in flight,
                        // two queued behind it, and no part read for a
                        // fourth.
                        assert_eq!((lane.in_flight(), lane.unsent()), (48, HELD - 48));
                        assert_eq!(lane.pool().free(), IDLE - HELD);
                        assert_eq!(f.reads(|r| r.count), 9);
                    }
                    // The lane thread alone makes few turns before it waits.
                    let waited = world(|w| w.turns) - turns;
                    let checks = if end == 2 { 10..=12 } else { 1..=1 };
                    assert!(
                        helpers != 0 || checks.contains(&(waited / CHECK_POLLS)),
                        "{held} {end} {waited}"
                    );
                });
            }
        }
    }
    // Preparing a part is no SEND wait and no ACK wait: with the clock at a
    // second per reading, a read whose helper holds a part through more
    // checks than the deadline allows still succeeds, as does one whose
    // lane thread prepares every part itself. The held part returns once
    // the lane made 16 checks' worth of turns after the helper took it.
    for helpers in [0, 2] {
        connected(1., |lane, rig| {
            let mut f = Fixture::new(rig);
            f.helpers = helpers;
            // How far the clock moved while the part was held.
            let moved = Rc::new(Cell::new(0.));
            let late = (helpers != 0).then(|| {
                let (open, latch) = mpsc::channel();
                let taken = Arc::new(AtomicBool::new(false));
                f.reads(|r| r.held_helper = Some((1, latch, Arc::clone(&taken))));
                let moved = Rc::clone(&moved);
                once(
                    move || taken.load(Ordering::Acquire),
                    move || {
                        let (turns, from) = world(|w| (w.turns, w.now));
                        // An act runs inside a poll, which cannot unwind: a
                        // part whose hold has ended leaves `moved` at 0.
                        script(When::Turn(turns + 16 * CHECK_POLLS), move || {
                            if open.send(()).is_ok() {
                                moved.set(world(|w| w.now) - from);
                            }
                        });
                    },
                )
            });
            let request = read_of(f.fd, 0, 3 * MIB);
            let (result, reader) = f.run(lane, rig, 7, &request);
            assert!(
                late.is_none_or(|late| !late.get()),
                "no helper took a part within {STALL:?}"
            );
            assert_eq!((f.outcome(result), reader.acks.len()), ((0, ""), 1));
            assert!(
                helpers == 0 || moved.get() > lane.timeout(),
                "the clock moved {} s while the part was held",
                moved.get()
            );
        });
    }
}

/// The same cells leave in the same order whether the lane thread
/// prepares every part or helpers prepare most: the reader holds each to
/// the file either way. Each part is prepared once, by one of them.
#[test]
fn helpers_prepare_the_cells_the_lane_thread_prepares() {
    for batch in [false, true] {
        connected(0., |lane, rig| {
            let holders = lane.holders();
            let mut f = Fixture::new(rig);
            f.helpers = 2;
            let request = if batch {
                mixed_batch(&f)
            } else {
                long_read(&f)
            };
            let (parts, cells) = (
                if batch {
                    12
                } else {
                    request.length.div_ceil(MIB)
                },
                cells_of(&request),
            );
            let (result, reader) = f.run(lane, rig, 7, &request);
            assert_eq!(f.records[0].error, 0);
            assert_eq!(result, Ok(()));
            assert_eq!(reader.sequences, passes(&[(0, cells)]));
            let phases = &f.records[0].phases;
            assert_eq!(phases.prepare_calls + phases.helper_parts, parts);
            let (count, helped) = f.reads(|r| (r.count, r.helped));
            assert_eq!(
                (u64::from(count), u64::from(helped)),
                (parts, phases.helper_parts)
            );
            // A retried pass and a failed part end their fills the same
            // way: no pread outlives the read, whose staging the next one
            // uses.
            let mut reader = f.reader(8, &request);
            reader.answers = VecDeque::from([(0, BAD)]);
            let tx = f.tx(8, &request);
            let (result, reader) = f.serves(lane, rig, reader, tx);
            assert_eq!(result, Ok(()));
            assert_eq!(reader.acks.last(), Some(&(cells, 0)));
            let before = f.reads(|r| r.count);
            f.reads(|r| r.fail = before + 5);
            let (result, _) = f.run(lane, rig, 9, &request);
            assert_eq!(result, Err(libc::EIO));
            assert_eq!(f.records[2].stage, "read_prepare");
            f.settled(lane, holders);
            assert_eq!((f.watch(|w| w.unclean), lane.pool().free()), (0, IDLE));
        });
    }
}

/// A group takes a slot for each of its cells and, before any thread
/// writes one, raises its watermark over what the preparation writes: the
/// header's place and the payload, and nothing after. A discarded group's
/// slots go back to the pool with it, so a shorter cell that takes one
/// later is padded with zeros. A batch entry starts a new cell, and a
/// retry may start at an entry's first cell or at a READ's 48-cell
/// boundary.
#[test]
fn a_group_marks_each_slot_over_the_cell_it_prepares() {
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        // Every free slot is clean: the rig's slab is zero, and no cell
        // was sent from it.
        let pool = lane.pool();
        let mut free = vec![0; pool.free()];
        assert!(pool.take(&mut free));
        for &slot in &free {
            pool.mark(slot, 0);
        }
        pool.give(&free);
        let ranges = [
            (f.fd, 5, 17),
            (f.fd + 1, STRIPE - 3, 65537),
            (f.fd, 9, MIB as u32),
        ];
        let request = batch_of(&ranges);
        let context = f.context(rig);
        // SAFETY: the fixture's live context.
        let c = unsafe { read::staged(&context) }.unwrap();
        let cells = Rc::new(Cells::new(c, f.tx(7, &request), 0, CHANNEL).unwrap());
        assert_eq!((cells.parts(), cells.first(0), cells.first(1)), (3, 0, 1));
        assert_eq!((cells.first(2), cells.first(3)), (3, 19));
        assert_eq!(
            [0, 1, 2, 3, 4, 19].map(|cell| cells.boundary(cell)),
            [Some(0), Some(1), None, Some(2), None, None]
        );
        let group = cells.group(lane, 0, 3, Gate::Pass).unwrap();
        let pool = lane.pool();
        assert_eq!((group.cells, pool.free()), (19, IDLE - 19));
        let lengths: Vec<usize> = [17, 65536, 1].into_iter().chain([65536; 16]).collect();
        for (&slot, &bytes) in group.slots[..19].iter().zip(&lengths) {
            assert_eq!(pool.dirty(slot), HEADER + bytes);
        }
        while let Some(index) = group.fill.claim() {
            group.fill.prepare(index);
        }
        assert_eq!(group.ready(), (3, 0));
        for (sequence, (&slot, &bytes)) in group.slots[..19].iter().zip(&lengths).enumerate() {
            let at = pool.at(slot);
            // SAFETY: a slot the group holds, a slot long, which its
            // preparation finished writing.
            let (slot, header) = unsafe {
                (
                    slice::from_raw_parts(at, protocol::TLShareCellSlotBytes as usize),
                    at.cast::<cell::Header>().read_unaligned(),
                )
            };
            let sequence = sequence as u64;
            let (entry, offset, length) = cell::batch_cell(request.entries(), sequence).unwrap();
            let payload = &slot[HEADER..HEADER + bytes];
            assert_eq!(length as usize, bytes);
            assert!(*payload == *patterned(offset + seed(ranges[entry].0), bytes));
            let sealed =
                cell::Header::data(CHANNEL, 7, sequence, offset, payload, false, crc::checksum);
            assert_eq!(header, sealed);
            assert!(slot[HEADER + bytes..].iter().all(|&byte| byte == 0));
        }
        let Group {
            fill,
            slots,
            cells: taken,
            ..
        } = group;
        drop(fill);
        pool.give(&slots[..taken]);
        // No parts, more than a group's, and parts past the last take no
        // slot.
        for (first, count) in [(0, 0), (0, 4), (2, 2), (3, 1)] {
            let group = cells.group(lane, first, count, Gate::Pass);
            assert_eq!(group.err(), Some(libc::EINVAL), "{first} {count}");
        }
        // A group the pool cannot hold waits for its slots, for as long as
        // the lane's timeout, and takes none when the wait ends without
        // them.
        let mut most = vec![0; IDLE - 15];
        assert!(lane.pool().take(&mut most));
        let turns = world(|w| w.turns);
        script(When::Turn(turns + 3), || world(|w| w.now += 11.));
        let group = cells.group(lane, 2, 1, Gate::Pass);
        let pool = lane.pool();
        assert_eq!((group.err(), pool.free()), (Some(libc::ETIMEDOUT), 15));
        assert_eq!(world(|w| w.turns), turns + CHECK_POLLS);
        pool.give(&most);
        // With the slots back, the group has them.
        let group = cells.group(lane, 2, 1, Gate::Pass).unwrap();
        assert_eq!((group.cells, world(|w| w.turns)), (16, turns + CHECK_POLLS));
        let Group { fill, slots, .. } = group;
        drop(fill);
        let pool = lane.pool();
        pool.give(&slots[..16]);
        // A READ's parts are 16 cells but the last, and its retries start
        // at every third part.
        let request = read_of(f.fd, 17, 4 * MIB + 65537);
        let cells = Cells::new(c, f.tx(8, &request), 0, CHANNEL).unwrap();
        assert_eq!([0, 1, 4, 5].map(|part| cells.first(part)), [0, 16, 64, 66]);
        assert_eq!(
            [0, 16, 47, 48, 96].map(|cell| cells.boundary(cell)),
            [Some(0), None, None, Some(3), Some(6)]
        );
        assert_eq!((f.reads(|r| r.count), pool.free()), (3, IDLE));
    });
}

/// Every cell's padding is zero, whatever its slot carried before: short
/// cells follow full ones through the same slots.
#[test]
fn a_cell_after_a_longer_one_in_its_slot_has_zero_padding() {
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let short: Vec<_> = (0..12).map(|i| (f.fd, i * 4099, 100 + i as u32)).collect();
        for round in 0..6 {
            let long = read_of(f.fd + 1, round * 31, 3 * MIB + 77);
            assert_eq!(f.run(lane, rig, 7 + 2 * round, &long).0, Ok(()));
            assert_eq!(f.run(lane, rig, 8 + 2 * round, &batch_of(&short)).0, Ok(()));
        }
        assert_eq!(f.watch(|w| (w.data, w.unclean)), (6 * (49 + 12), 0));
        assert_eq!(lane.pool().free(), IDLE);
    });
}

/// The read profile's phases at the points the engine keeps: the lane
/// thread's parts, the queued cells, the turns, and the cold start from
/// the take. Advice is asked for the transaction's parts and none counts
/// on the device once the read ended, a failed one's included.
#[test]
fn a_read_reports_its_phases_and_releases_its_advice() {
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        f.device = Some(DEVICE);
        f.preflight = Duration::from_millis(5);
        let request = long_read(&f);
        let parts = request.length.div_ceil(MIB);
        assert_eq!(f.run(lane, rig, 7, &request).0, Ok(()));
        let p = &f.records[0].phases;
        assert_eq!((p.prepare_calls, p.helper_parts), (parts, 0));
        // A part is queued once prepared, alone or with those prepared
        // while a window's ACK was awaited, and each iteration of the lane
        // loop makes one turn.
        assert!((1..=parts).contains(&p.send_posts));
        assert!(p.send_polls >= 3 && p.ack_polls >= 1);
        assert!(p.cold_first_post_ns >= 5_000_000);
        assert!(p.total_ns >= p.prepare_ns + p.post_ns + p.send_poll_ns + p.ack_poll_ns);
        // The lane took the request once, each group waited for its slots,
        // and a front that turns its lane itself never rests.
        assert_eq!((p.takes, p.takes_parked), (1, 0));
        assert!(p.slot_waits >= 1 && p.slot_wait_ns <= p.total_ns);
        let rests = [
            p.rests_watched,
            p.rest_watched_ns,
            p.rests_woken,
            p.rest_woken_ns,
            p.rests_slice,
            p.rest_slice_ns,
            p.rest_missed,
        ];
        assert_eq!(rests, [0; 7]);
        // Its descriptor has no file: the kernel took none of the advice.
        assert_eq!((p.advised, p.successors, p.boundary_ns), (0, 0, 0));
        assert_eq!(read_advice::device(DEVICE).held(), 0);
        f.reads(|r| r.fail = r.count + 4);
        let request = mixed_batch(&f);
        assert_eq!(f.run(lane, rig, 8, &request).0, Err(libc::EIO));
        assert_eq!(read_advice::device(DEVICE).held(), 0);
        assert!(f.records[1].phases.total_ns > 0);
    });
}

/// A context or a transaction the engine cannot serve ends the lane
/// before any pread or cell: staging that is missing, short or inside the
/// slab, a transaction the lane's checks would never admit, and a request
/// the lane does not have open.
#[test]
fn a_malformed_context_or_transaction_reads_nothing() {
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let request = long_read(&f);
        opens(lane, 7, &request);
        let good = f.context(rig);
        for fault in 0..5 {
            let mut bad = ReadContext { ..good };
            match fault {
                0 => bad.staging = ptr::null_mut(),
                1 => bad.staging_bytes = DEPTH * PART_BYTES - 1,
                2 => bad.staging = bad.slab,
                3 => bad.slab = ptr::null_mut(),
                _ => {}
            }
            let context = if fault == 4 {
                ptr::null()
            } else {
                &raw const bad
            };
            let tx = f.tx(7, &request);
            // SAFETY: invalid fields are rejected before any I/O.
            let result = unsafe { serve(context, lane, tx, Instant::now(), 0, &mut f) };
            assert_eq!(f.outcome(result), (libc::EINVAL, "read_prepare"), "{fault}");
        }
        // A READ of no bytes, and a batch entry with no descriptor.
        let mut tx = f.tx(7, &request);
        tx.length = 0;
        // SAFETY: the fixture's context; nothing is read.
        let result = unsafe { serve(&good, lane, tx, Instant::now(), 0, &mut f) };
        assert_eq!(f.outcome(result), (libc::EINVAL, "read_prepare"));
        let batch = mixed_batch(&f);
        opens(lane, 8, &batch);
        let mut tx = f.tx(8, &batch);
        tx.entries[11].descriptor = -1;
        // SAFETY: as above.
        let result = unsafe { serve(&good, lane, tx, Instant::now(), 0, &mut f) };
        assert_eq!(f.outcome(result), (libc::EINVAL, "read_batch_prepare"));
        // Request 9 was never opened.
        let tx = f.tx(9, &request);
        // SAFETY: as above.
        let result = unsafe { serve(&good, lane, tx, Instant::now(), 0, &mut f) };
        assert_eq!(f.outcome(result), (libc::EINVAL, "read_prepare"));
        assert_eq!((f.reads(|r| r.count), f.watch(|w| w.data)), (0, 0));
        assert_eq!(lane.pool().free(), IDLE);
    });
}

/// A batch of `count` entries of a whole part each, 16 cells an entry, of
/// the file of `fd` from `at`.
fn whole(fd: c_int, at: u64, count: u64) -> cell::Request {
    let ranges: Vec<_> = (0..count)
        .map(|index| (fd, at + index * MIB, MIB as u32))
        .collect();
    batch_of(&ranges)
}
/// The first `count` entries of the batch `request`.
fn head(request: &cell::Request, count: usize) -> cell::Request {
    let ranges: Vec<_> = request.entries()[..count]
        .iter()
        .map(|entry| (entry.handle as c_int, entry.offset, entry.length))
        .collect();
    batch_of(&ranges)
}
/// The successors a record counts: admitted, ready, abandoned.
fn successors(record: &Record) -> (u64, u64, u64) {
    let p = &record.phases;
    (p.successors, p.successors_ready, p.successors_abandoned)
}

/// A batch the client opens while another is in flight is checked at once,
/// and its cells follow the first's last cell: all of them leave before
/// the first's ACK, which a slow client sends late. Each request ends at
/// its own ACK, in order, and admission is checked again when the second
/// becomes the first.
#[test]
fn a_second_batch_follows_the_firsts_last_cell_before_its_ack() {
    for count in [1, 3, 4, 12] {
        connected(0., |lane, rig| {
            let mut f = Fixture::new(rig);
            let first = whole(f.fd, 5, 12);
            let second = head(&mixed_batch(&f), count);
            let cells = cells_of(&second);
            let mut one = f.reader(7, &first);
            one.delay = 200;
            // The client sends it within the last 3 MiB of the first.
            let mut two = f.reader(8, &second);
            two.after = BATCH_MAX - 48;
            let (result, readers) = f.chains(lane, rig, vec![one, two]);
            assert_eq!(result, Ok(()), "{count}");
            assert_eq!(readers[0].sequences, passes(&[(0, BATCH_MAX)]));
            assert_eq!(readers[1].sequences, passes(&[(0, cells)]));
            assert_eq!(readers[0].acks, [(BATCH_MAX, 0)]);
            assert_eq!(readers[1].acks, [(cells, 0)]);
            assert!(at(8, Saw::Request) < at(7, Saw::Data(BATCH_MAX - 1)));
            assert!(at(7, Saw::Data(BATCH_MAX - 1)) < at(8, Saw::Data(0)));
            assert!(at(8, Saw::Data(cells - 1)) < at(7, Saw::Ack(BATCH_MAX, 0)));
            assert_eq!(f.reported(), [(7, 0), (8, 0)]);
            assert_eq!((&f.admits[..], f.rechecks.get()), (&[8][..], 1));
            // The second's first cells were queued behind the first's last.
            assert_eq!(successors(&f.records[0]), (1, 1, 0));
            assert_eq!(f.records[0].phases.boundary_ns, 0);
            assert_eq!(successors(&f.records[1]), (0, 0, 0));
            // The first's record counts both takes: its own and the
            // second's.
            assert_eq!(
                (f.records[0].phases.takes, f.records[1].phases.takes),
                (2, 0)
            );
            let record = &f.records[1];
            let bytes: u64 = second.entries().iter().map(|e| u64::from(e.length)).sum();
            assert_eq!(
                (record.batch, record.messages, record.bytes),
                (true, count as u64, bytes)
            );
            assert_eq!(f.reads(|r| r.count), 12 + count as u32);
            assert_eq!(f.watch(|w| (w.data, w.unclean)), (BATCH_MAX + cells, 0));
            assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
            assert!(!lane.open(7) && !lane.open(8));
        });
    }
}

/// When the first request ends, the second becomes the first and a new
/// second may follow it: a chain of batches of every size is served in
/// order, each in whole and each part read once, whoever prepares it.
#[test]
fn a_chain_of_batches_is_served_in_order() {
    for helpers in [0, 2] {
        connected(0., |lane, rig| {
            let mut f = Fixture::new(rig);
            f.helpers = helpers;
            let mixed = mixed_batch(&f);
            let requests = [
                whole(f.fd, 5, 12),
                mixed,
                head(&mixed, 3),
                head(&mixed, 1),
                whole(f.fd + 1, 9, 12),
                head(&mixed, 2),
            ];
            let mut readers = Vec::new();
            for (index, request) in requests.iter().enumerate() {
                let mut reader = f.reader(7 + index as u64, request);
                // A client's ACK takes a few turns, and each request goes
                // once at most 3 MiB of the one before it are left to land.
                reader.delay = 8;
                if index > 0 {
                    reader.after = cells_of(&requests[index - 1]).saturating_sub(48);
                }
                readers.push(reader);
            }
            let (result, readers) = f.chains(lane, rig, readers);
            assert_eq!(result, Ok(()));
            let mut acked = 0;
            for (reader, request) in readers.iter().zip(&requests) {
                let cells = cells_of(request);
                assert_eq!(reader.sequences, passes(&[(0, cells)]), "{}", reader.id);
                assert_eq!(reader.acks, [(cells, 0)]);
                assert!(reader.finals.is_empty() && !lane.open(reader.id));
                // The requests end in the order they were opened.
                let ack = at(reader.id, Saw::Ack(cells, 0));
                assert!(acked <= ack);
                acked = ack;
            }
            let ids: Vec<_> = (7..13).map(|id| (id, 0)).collect();
            assert_eq!(f.reported(), ids);
            assert_eq!(
                (&f.admits[..], f.rechecks.get()),
                (&[8, 9, 10, 11, 12][..], 5)
            );
            for (index, record) in f.records.iter().enumerate() {
                let (admitted, _, abandoned) = successors(record);
                assert_eq!((admitted, abandoned), (u64::from(index < 5), 0));
                assert_eq!(record.messages, u64::from(requests[index].count));
            }
            let (parts, cells) = requests.iter().fold((0, 0), |(parts, cells), request| {
                (parts + request.count, cells + cells_of(request))
            });
            assert_eq!(f.reads(|r| r.count), parts);
            assert_eq!(f.watch(|w| (w.data, w.unclean)), (cells, 0));
            assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
        });
    }
}

/// The most rests in a row, since step `from` of the log a session keeps
/// of its front, that each parked a whole slice: a watch that saw nothing
/// and a park that lasted its slice, with nothing else between them.
fn whole_slices(log: &Mutex<Vec<Step>>, from: usize) -> usize {
    let steps = log.lock().unwrap_or_else(PoisonError::into_inner);
    let (mut run, mut most) = (0, 0);
    for step in &steps[from..] {
        match step {
            Step::Watch(_, false) => continue,
            Step::Park(_, Rest::Slice) => run += 1,
            _ => run = 0,
        }
        most = most.max(run);
    }
    most
}

/// A session whose helpers fill a group while its cells are on the link
/// rests until a part is ready, and a helper that publishes one ends the
/// rest, however few cells are on their way. Here the link and the session
/// have threads of their own, as in the product, and the test's thread is
/// the client: the wire holds the first group's three cells while the
/// helpers fill the second, one of whose parts waits for the test, and the
/// session rests a whole slice at a time, again and again, while it waits
/// for that part. Every cell leaves once and in order, and each part is
/// read once.
#[test]
fn a_filling_session_rests_until_a_helper_publishes() {
    world(|w| *w = World::default());
    let rig = Rig::made(SLOTS, false);
    let mut f = Fixture::new(&rig);
    f.helpers = 2;
    // The first helper part of the second group waits for the test: the
    // session thread prepares its own part in parallel, then rests until
    // the helper publishes its part.
    let (open, latch) = mpsc::channel();
    let taken = Arc::new(AtomicBool::new(false));
    f.reads(|r| r.held_helper = Some((4, latch, Arc::clone(&taken))));
    let small = 64 << 10;
    let mut ranges: Vec<_> = (0..3).map(|at| (f.fd, at * small, small as u32)).collect();
    ranges.extend((1..4).map(|at| (f.fd, at * MIB, MIB as u32)));
    let request = batch_of(&ranges);
    let cells = cells_of(&request);
    let tx = f.tx(7, &request);
    let reads = Arc::clone(&f.reads);
    let slab = Lent((rig.context.slab, rig.context.slab_bytes));
    let log = Arc::new(Mutex::new(Vec::new()));
    let steps = Arc::clone(&log);
    rig.hold();
    let (stop, links) = (AtomicBool::new(false), AtomicUsize::new(0));
    thread::scope(|scope| {
        // The closure owns the latch's sender: if the test fails, the held
        // part returns before the scope waits for the session.
        let open = open;
        let mut running = Running::new(scope, &rig, &stop, &links);
        let session = running.session(CHANNEL, &REAL, move |lane| {
            let (slab, mut f) = (slab, f);
            f.reads(|r| r.lane = Some(thread::current().id()));
            STEPS.set(Some(steps));
            let context = ReadContext {
                stop: Stop {
                    own: &f.stop,
                    process: ptr::null(),
                },
                slab: slab.0.0,
                slab_bytes: slab.0.1,
                staging: f.staging.as_mut_ptr(),
                staging_bytes: f.staging.len(),
                lanes: 0,
                lane: 0,
            };
            assert!(matches!(takes(lane), Ok(Event::Request { id: 7, .. })));
            // SAFETY: the fixture's staging is live and apart from the
            // rig's slab, which the lane's pool cuts; this thread alone
            // serves the lane.
            let result = unsafe { serve(&context, lane, tx, Instant::now(), 2, &mut f) };
            (result, f)
        });
        running.starts(&rig, 1);
        on(CHANNEL, |c| c.request(7, &request));
        // The helper holds its part, the other two parts are read, and the
        // session rests two whole slices in a row, with nothing changed,
        // before the test lets the part go.
        until("the held part", || taken.load(Ordering::Acquire));
        until("the other parts", || {
            reads.lock().unwrap().starts.len() >= 5
        });
        let from = log.lock().unwrap().len();
        until("two whole slices' rests in a row", || {
            whole_slices(&log, from) >= 2
        });
        open.send(()).expect("the held part waits for the test");
        // The held part was read while the link held the first group.
        until("the held part's read", || {
            reads.lock().unwrap().starts.len() >= 6
        });
        release(&rig.wire);
        let landed = lands("the batch", cells as usize);
        on(CHANNEL, |c| c.ack(7, cells, 0));
        let (result, f) = session.join().unwrap();
        assert_eq!(result, Ok(()));
        let sequences: Vec<u64> = landed.iter().map(|cell| cell.3).collect();
        assert_eq!(sequences, (0..cells).collect::<Vec<_>>());
        assert_eq!(f.reported(), [(7, 0)]);
        // It rested a whole slice at a time while nothing changed, and each
        // helper's part signalled.
        let phases = &f.records[0].phases;
        assert!(phases.rests_slice >= 2, "{}", phases.rests_slice);
        assert_eq!(phases.rest_missed, 0);
        assert_eq!(f.reads(|r| (r.count, r.starts.len())), (6, 6));
        assert!(f.reads(|r| r.helped) > 0);
        running.stops();
    });
}

/// While cells of the first group are in flight on the wire (`sending == true`),
/// the session thread and both helpers prepare all three parts of the second
/// group concurrently (3-way parallel Fill): a 3-party barrier across Group 2's
/// preads only completes if all three threads participate simultaneously.
#[test]
fn session_and_helpers_prepare_all_three_parts_in_parallel_while_sending() {
    world(|w| *w = World::default());
    let rig = Rig::made(SLOTS, false);
    let mut f = Fixture::new(&rig);
    f.helpers = 2;
    let barrier = Arc::new(std::sync::Barrier::new(3));
    f.reads(|r| r.barrier = Some((4, Arc::clone(&barrier))));
    let small = 64 << 10;
    let mut ranges: Vec<_> = (0..3).map(|at| (f.fd, at * small, small as u32)).collect();
    ranges.extend((1..4).map(|at| (f.fd, at * MIB, MIB as u32)));
    let request = batch_of(&ranges);
    let cells = cells_of(&request);
    let tx = f.tx(7, &request);
    let reads = Arc::clone(&f.reads);
    let slab = Lent((rig.context.slab, rig.context.slab_bytes));
    rig.hold();
    let (stop, open) = (AtomicBool::new(false), AtomicUsize::new(0));
    thread::scope(|scope| {
        let mut running = Running::new(scope, &rig, &stop, &open);
        let session = running.session(CHANNEL, &REAL, move |lane| {
            let (slab, mut f) = (slab, f);
            f.reads(|r| r.lane = Some(thread::current().id()));
            let context = ReadContext {
                stop: Stop {
                    own: &f.stop,
                    process: ptr::null(),
                },
                slab: slab.0.0,
                slab_bytes: slab.0.1,
                staging: f.staging.as_mut_ptr(),
                staging_bytes: f.staging.len(),
                lanes: 0,
                lane: 0,
            };
            assert!(matches!(takes(lane), Ok(Event::Request { id: 7, .. })));
            // SAFETY: the fixture's staging is live and apart from the
            // rig's slab, which the lane's pool cuts; this thread alone
            // serves the lane.
            let result = unsafe { serve(&context, lane, tx, Instant::now(), 2, &mut f) };
            (result, f)
        });
        running.starts(&rig, 1);
        on(CHANNEL, |c| c.request(7, &request));
        // All 3 parts of Group 2 pass the 3-party barrier while Group 1's
        // SENDs remain held on the wire.
        until("all three parts of group 2 finished in parallel", || {
            reads.lock().unwrap().starts.len() == 6
        });
        release(&rig.wire);
        let landed = lands("the batch", cells as usize);
        on(CHANNEL, |c| c.ack(7, cells, 0));
        let (result, f) = session.join().unwrap();
        assert_eq!(result, Ok(()));
        let sequences: Vec<u64> = landed.iter().map(|cell| cell.3).collect();
        assert_eq!(sequences, (0..cells).collect::<Vec<_>>());
        assert_eq!(f.reported(), [(7, 0)]);
        // The session prepared at least one part of Group 2 alongside the 2 helpers.
        let phases = &f.records[0].phases;
        assert_eq!(phases.prepare_calls + phases.helper_parts, 6);
        assert!(phases.prepare_calls >= 1);
        assert!(phases.helper_parts >= 2);
        running.stops();
    });
}

/// A session whose one cell the link holds on the wire rests a whole slice
/// at a time while it waits for that SEND, with no helper and nothing else
/// to bring news: each rest of a slice is one that missed no signal, since
/// nothing that should have ended it came.
#[test]
fn a_rest_that_waits_for_its_own_cells_times_out_without_missing_a_signal() {
    world(|w| *w = World::default());
    let rig = Rig::made(SLOTS, false);
    let mut f = Fixture::new(&rig);
    f.helpers = 0;
    let request = batch_of(&[(f.fd, 0, 4096)]);
    let tx = f.tx(7, &request);
    let slab = Lent((rig.context.slab, rig.context.slab_bytes));
    let log = Arc::new(Mutex::new(Vec::new()));
    let steps = Arc::clone(&log);
    rig.hold();
    let (stop, open) = (AtomicBool::new(false), AtomicUsize::new(0));
    thread::scope(|scope| {
        let mut running = Running::new(scope, &rig, &stop, &open);
        let session = running.session(CHANNEL, &REAL, move |lane| {
            let (slab, mut f) = (slab, f);
            STEPS.set(Some(steps));
            let context = ReadContext {
                stop: Stop {
                    own: &f.stop,
                    process: ptr::null(),
                },
                slab: slab.0.0,
                slab_bytes: slab.0.1,
                staging: f.staging.as_mut_ptr(),
                staging_bytes: f.staging.len(),
                lanes: 0,
                lane: 0,
            };
            assert!(matches!(takes(lane), Ok(Event::Request { id: 7, .. })));
            // SAFETY: the fixture's staging is live and apart from the
            // rig's slab, which the lane's pool cuts; this thread alone
            // serves the lane.
            let result = unsafe { serve(&context, lane, tx, Instant::now(), 0, &mut f) };
            (result, f)
        });
        running.starts(&rig, 1);
        on(CHANNEL, |c| c.request(7, &request));
        // The session's one cell is on the wire, which holds it, and the
        // session rests a whole slice for its SEND.
        until("the held SEND", || rig.wire.posted(1).0 == 1);
        let from = log.lock().unwrap().len();
        until("a whole slice's rest", || whole_slices(&log, from) >= 1);
        release(&rig.wire);
        lands("the cell", 1);
        on(CHANNEL, |c| c.ack(7, 1, 0));
        let (result, f) = session.join().unwrap();
        assert_eq!(result, Ok(()));
        assert_eq!(f.reported(), [(7, 0)]);
        let phases = &f.records[0].phases;
        assert!(phases.rests_slice >= 1);
        assert!(
            phases.rest_slice_ns >= phases.rests_slice * 250_000,
            "{} ns in {} slices",
            phases.rest_slice_ns,
            phases.rests_slice
        );
        assert_eq!(phases.rest_missed, 0);
        running.stops();
    });
}

/// Parts the session's thread prepared itself, by their place in the
/// group, are not a helper's: handing only those brings no news.
#[test]
fn a_part_this_thread_prepared_is_no_helpers() {
    assert!(!helped(0b010, 1, 1));
    assert!(helped(0b010, 0, 2));
    assert!(!helped(0b111, 0, 3));
    assert!(helped(0, 2, 1));
}

/// A step after a rest of a whole slice counts a missed signal only when it
/// finds news while the count has not moved since the rest began: parts a
/// helper prepared, an event its poll took under the lock (`Lane::relook`)
/// or a group to plan.
#[test]
fn a_rest_is_missed_only_when_news_moved_no_count() {
    assert!(missed(5, 5, true, false, false));
    assert!(missed(5, 5, false, true, false));
    assert!(missed(5, 5, false, false, true));
    assert!(!missed(5, 6, true, true, true));
    assert!(!missed(5, 5, false, false, false));
}

/// Runs `act` at each turn of the lane from the next one on, for as long
/// as the test's world lasts.
fn every_turn(act: Rc<dyn Fn()>) {
    script(When::Turn(0), move || {
        act();
        every_turn(act);
    });
}

/// A batch its client has open alone names no cell for the link's thread
/// to watch before the lane took its successor cell, the last of the
/// fewest entries after which at most SUCCESSOR_LEAD_BYTES are left: no
/// successor's REQUEST comes before that cell landed. The thread watches
/// that cell, then, once the successor opened, the first's last cell, then
/// the successor's own cells. Once the loop ended the session listens for
/// its next REQUEST.
#[test]
fn a_served_batch_watches_no_cell_before_its_successor_cell() {
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let (first, second) = (whole(f.fd, 5, 8), whole(f.fd + 1, 9, 5));
        let one = f.reader(7, &first);
        // The client sends it once the first's successor cell, 79, landed.
        let mut two = f.reader(8, &second);
        two.after = 5 * PART as u64;
        // At each turn: the cells the session queued of each, and what the
        // channel needs.
        let samples = Rc::new(RefCell::new(Vec::new()));
        let (probe, sampled) = (lane.probe(), Rc::clone(&samples));
        every_turn(Rc::new(move || {
            let (need, _, first) = probe(7);
            sampled.borrow_mut().push((first, probe(8).2, need));
        }));
        let (result, _) = f.chains(lane, rig, vec![one, two]);
        assert_eq!(result, Ok(()));
        assert_eq!(f.reported(), [(7, 0), (8, 0)]);
        let watches = |request, sequence| Need::Answer(Trigger { request, sequence });
        let cells = [
            watches(7, 79),
            watches(7, 127),
            watches(8, 31),
            watches(8, 79),
        ];
        let mut successor = false;
        for &(first, second, need) in samples.borrow().iter() {
            if let (Some(queued), None) = (first, second)
                && queued <= 79
            {
                assert_eq!(need, Need::Idle, "{queued} cells of the first");
            }
            if let Need::Answer(cell) = need {
                assert!(cells.contains(&need), "{cell:?}");
                assert!(cell.request == 7 || second.is_some(), "{cell:?}");
                successor |= need == watches(7, 79);
            }
        }
        assert!(successor, "the first's successor cell watched");
        assert!(lane.probe()(8).1, "a session that listens");
    });
}

/// A second request sent just before the first's last ACK is checked
/// while the first is still the first, and served once that ACK was acted
/// on. One sent after that ACK is not this serve's: the lane hands it out
/// when it is idle.
#[test]
fn a_second_sent_around_the_firsts_ack_is_served_after_it() {
    // The REQUEST and the ACK leave in one turn of the client, in that
    // order: behind a whole batch, and behind one cell.
    for first in [12, 0] {
        connected(0., |lane, rig| {
            let mut f = Fixture::new(rig);
            let first = if first == 0 {
                batch_of(&[(f.fd, 3, 1)])
            } else {
                whole(f.fd, 5, first)
            };
            let (second, cells) = (mixed_batch(&f), cells_of(&first));
            let one = f.reader(7, &first);
            let mut two = f.reader(8, &second);
            two.after = cells;
            let (result, readers) = f.chains(lane, rig, vec![one, two]);
            assert_eq!(result, Ok(()));
            assert!(at(7, Saw::Data(cells - 1)) < at(8, Saw::Request));
            assert!(at(8, Saw::Request) < at(7, Saw::Ack(cells, 0)));
            assert!(at(7, Saw::Ack(cells, 0)) < at(8, Saw::Data(0)));
            assert_eq!(readers[1].sequences, passes(&[(0, 77)]));
            assert_eq!(f.reported(), [(7, 0), (8, 0)]);
            assert_eq!((&f.admits[..], f.rechecks.get()), (&[8][..], 1));
            // None of its cells was queued before it was the first.
            assert_eq!(successors(&f.records[0]), (1, 0, 0));
            assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
        });
    }
    // Behind a first whose cells all completed, with its ACK still to
    // come: the link idled from then to the second's first cells.
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let (first, second) = (whole(f.fd, 5, 3), mixed_batch(&f));
        let mut one = f.reader(7, &first);
        one.delay = 50;
        let mut two = f.reader(8, &second);
        two.after = 48;
        let (result, readers) = f.chains(lane, rig, vec![one, two]);
        assert_eq!(result, Ok(()));
        assert!(at(8, Saw::Data(76)) < at(7, Saw::Ack(48, 0)));
        assert_eq!(readers[1].acks, [(77, 0)]);
        assert_eq!(successors(&f.records[0]), (1, 0, 0));
        assert!(f.records[0].phases.boundary_ns > 0);
        assert_eq!(lane.pool().free(), IDLE);
    });
    // The ACK, then the REQUEST.
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let (first, second) = (whole(f.fd, 5, 3), mixed_batch(&f));
        let mut one = f.reader(7, &first);
        one.mute = true;
        opens(lane, 7, &first);
        let turns = world(|w| w.turns);
        script(When::Turn(turns + 40), move || {
            sends(|c| {
                c.ack(7, 48, 0);
                c.request(8, &second);
            })
        });
        let tx = f.tx(7, &first);
        let (result, one) = f.answers(lane, rig, one, tx);
        assert_eq!(result, Ok(()));
        assert_eq!(one.sequences, passes(&[(0, 48)]));
        assert_eq!(f.reported(), [(7, 0)]);
        assert!(f.admits.is_empty() && f.rechecks.get() == 0);
        let event = Event::Request {
            id: 8,
            request: second,
        };
        assert_eq!(lane.poll(), Ok(Some(event)));
        let (reader, tx) = (f.reader(8, &second), f.tx(8, &second));
        let (result, reader) = f.answers(lane, rig, reader, tx);
        assert_eq!((result, &reader.acks[..]), (Ok(()), &[(77, 0)][..]));
        assert_eq!(lane.pool().free(), IDLE);
    });
}

/// A retry pass of the first goes behind the cells of the second that the
/// lane already has, and ahead of the parts of the second no group has
/// yet. The second is not dropped: each of its cells leaves once, and each
/// of its parts is read once. A second that became the first retries the
/// same way, with its own second behind it.
#[test]
fn a_retry_of_the_first_keeps_the_second() {
    for entry in [0, 5, 11] {
        connected(0., |lane, rig| {
            let mut f = Fixture::new(rig);
            let (first, second) = (whole(f.fd, 5, 12), whole(f.fd + 1, 9, 12));
            let mut one = f.reader(7, &first);
            one.answers = VecDeque::from([(entry * 16, BAD)]);
            one.delay = 3;
            let mut two = f.reader(8, &second);
            two.after = BATCH_MAX - 48;
            let (result, readers) = f.chains(lane, rig, vec![one, two]);
            assert_eq!(result, Ok(()), "{entry}");
            assert_eq!(
                readers[0].sequences,
                passes(&[(0, BATCH_MAX), (entry * 16, BATCH_MAX)])
            );
            assert_eq!(readers[0].acks, [(entry * 16, BAD), (BATCH_MAX, 0)]);
            assert_eq!(readers[1].sequences, passes(&[(0, BATCH_MAX)]));
            assert_eq!(readers[1].acks, [(BATCH_MAX, 0)]);
            // Cells of the second were on the link before the retry was
            // asked for, and the retry's last cell left before the
            // second's.
            let retry = at(7, Saw::Ack(entry * 16, BAD));
            assert!(at(8, Saw::Data(0)) < retry, "{entry}");
            let resent = TRACE.with_borrow(|trace| {
                let last = (7, Saw::Data(BATCH_MAX - 1));
                trace.iter().rposition(|&entry| entry == last).unwrap()
            });
            assert!(retry < resent && resent < at(8, Saw::Data(BATCH_MAX - 1)));
            assert_eq!(f.reported(), [(7, 0), (8, 0)]);
            assert_eq!(successors(&f.records[0]), (1, 1, 0));
            let starts = f.reads(|r| r.starts.clone());
            for part in 0..12 {
                let read = |fd: c_int, at: u64| {
                    let start = (fd, at + part * MIB);
                    starts.iter().filter(|&&read| read == start).count()
                };
                assert_eq!(read(f.fd, 5), 1 + usize::from(part >= entry), "{part}");
                assert_eq!(read(f.fd + 1, 9), 1, "{entry} {part}");
            }
            assert_eq!(f.watch(|w| w.unclean), 0);
            assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
        });
    }
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let mixed = mixed_batch(&f);
        let requests = [head(&mixed, 3), mixed, whole(f.fd + 1, 9, 4)];
        let firsts = firsts(&mixed);
        let one = f.reader(7, &requests[0]);
        let mut two = f.reader(8, &requests[1]);
        two.answers = VecDeque::from([(firsts[4], BAD)]);
        two.delay = 3;
        let mut three = f.reader(9, &requests[2]);
        three.after = 77 - 48;
        let (result, readers) = f.chains(lane, rig, vec![one, two, three]);
        assert_eq!(result, Ok(()));
        assert_eq!(readers[1].sequences, passes(&[(0, 77), (firsts[4], 77)]));
        assert_eq!(readers[1].acks, [(firsts[4], BAD), (77, 0)]);
        assert_eq!(readers[2].sequences, passes(&[(0, 64)]));
        assert!(at(9, Saw::Data(0)) < at(8, Saw::Ack(firsts[4], BAD)));
        assert_eq!(f.reported(), [(7, 0), (8, 0), (9, 0)]);
        assert_eq!(f.reads(|r| r.count), 3 + 12 + 8 + 4);
        assert_eq!(lane.pool().free(), IDLE);
    });
}

/// A second request the server's checks refuse gets one FINAL in its
/// place: after the first's last cell, before the first's ACK is acted on.
/// The refusal is no read failure: the first ends as it would alone, the
/// lane goes on, and the client may open another request behind the first.
#[test]
fn a_refused_second_gets_its_final_behind_the_firsts_cells() {
    for status in [libc::EBADF, libc::EIO, libc::ENOTSUP] {
        for count in [1, 12] {
            connected(0., |lane, rig| {
                let mut f = Fixture::new(rig);
                f.refusals.push((8, status));
                let (first, mixed) = (whole(f.fd, 5, 12), mixed_batch(&f));
                let mut one = f.reader(7, &first);
                one.delay = 50;
                let mut two = f.reader(8, &head(&mixed, count));
                two.after = 100;
                // A request behind the first once the refused one is over.
                let mut three = f.reader(9, &mixed);
                three.after = 150;
                let (result, readers) = f.chains(lane, rig, vec![one, two, three]);
                assert_eq!(result, Ok(()), "{status} {count}");
                assert_eq!(readers[0].sequences, passes(&[(0, BATCH_MAX)]));
                assert!(readers[1].sequences.is_empty() && readers[1].acks.is_empty());
                assert_eq!(readers[1].finals.len(), 1);
                let last = &readers[1].finals[0];
                assert_eq!(
                    (last.kind, last.request, last.status, last.flags),
                    (FINAL, 8, status as u32, REFUSED)
                );
                assert_eq!((last.sequence, last.offset, last.payload), (0, 0, 0));
                let refusal = at(8, Saw::Final(status as u32));
                assert!(at(7, Saw::Data(BATCH_MAX - 1)) < refusal);
                assert!(refusal < at(9, Saw::Request));
                assert!(at(9, Saw::Request) < at(7, Saw::Ack(BATCH_MAX, 0)));
                assert_eq!(readers[2].sequences, passes(&[(0, 77)]));
                assert_eq!(f.reported(), [(7, 0), (9, 0)]);
                assert_eq!((&f.admits[..], f.rechecks.get()), (&[8, 9][..], 1));
                // A refused request is no successor.
                assert_eq!(successors(&f.records[0]).0, 1);
                assert_eq!(f.reads(|r| r.count), 12 + 12);
                assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
                assert!(!lane.open(8));
            });
        }
    }
    // A refusal alone behind the first: the lane serves no read once the
    // first ended, and takes its next request.
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        f.refusals.push((8, libc::ENOENT));
        let (first, mixed) = (whole(f.fd, 5, 12), mixed_batch(&f));
        let (one, mut two) = (f.reader(7, &first), f.reader(8, &mixed));
        two.after = 150;
        let (result, readers) = f.chains(lane, rig, vec![one, two]);
        assert_eq!(result, Ok(()));
        assert_eq!(readers[1].finals.len(), 1);
        assert_eq!(f.reported(), [(7, 0)]);
        assert_eq!(successors(&f.records[0]), (0, 0, 0));
        assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
        let (result, reader) = f.run(lane, rig, 9, &mixed);
        assert_eq!((result, &reader.acks[..]), (Ok(()), &[(77, 0)][..]));
    });
}

/// Of two batches open at once, the one its client gives up ends alone.
/// A cancelled second leaves the first to end at its ACK, whether the
/// server admitted the second or refused it, and a cancelled first gives
/// its place to the second, which is served in whole after admission was
/// checked again. Each cancelled request has one FINAL and one report, and
/// the lane serves the next request.
#[test]
fn a_cancelled_batch_ends_alone_beside_another() {
    // The second, given up as soon as it was sent.
    for refused in [false, true] {
        connected(0., |lane, rig| {
            let mut f = Fixture::new(rig);
            if refused {
                f.refusals.push((8, libc::ENOENT));
            }
            let (first, mixed) = (whole(f.fd, 5, 12), mixed_batch(&f));
            let mut one = f.reader(7, &first);
            one.delay = 50;
            let mut two = f.reader(8, &head(&mixed, 3));
            two.after = 100;
            two.cancel = Some(0);
            let (result, readers) = f.chains(lane, rig, vec![one, two]);
            assert_eq!(result, Ok(()), "{refused}");
            assert_eq!(readers[0].sequences, passes(&[(0, BATCH_MAX)]));
            assert_eq!(readers[0].acks, [(BATCH_MAX, 0)]);
            assert!(readers[0].finals.is_empty());
            // Nothing of the second but its FINAL, which says ECANCELED
            // whatever the server's checks made of the request.
            assert!(readers[1].sequences.is_empty() && readers[1].acks.is_empty());
            assert_eq!(readers[1].finals.len(), 1);
            let last = &readers[1].finals[0];
            assert_eq!(
                (last.kind, last.request, last.status, last.flags),
                (FINAL, 8, CANCELLED, 0)
            );
            assert!(at(8, Saw::Cancel) < at(8, Saw::Final(CANCELLED)));
            assert!(at(8, Saw::Final(CANCELLED)) < at(7, Saw::Ack(BATCH_MAX, 0)));
            // A refused request is reported nowhere, cancelled or not.
            let reported = [(8, libc::ECANCELED), (7, 0)];
            assert_eq!(f.reported(), reported[usize::from(refused)..]);
            assert_eq!(f.admits, [8]);
            assert_eq!(f.reads(|r| r.count), 12);
            assert_eq!(f.watch(|w| (w.data, w.unclean)), (BATCH_MAX, 0));
            assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
            assert!(!lane.open(7) && !lane.open(8));
            let (result, reader) = f.run(lane, rig, 9, &mixed);
            assert_eq!((result, &reader.acks[..]), (Ok(()), &[(77, 0)][..]));
        });
    }
    // The first, given up with the second open behind it.
    for helpers in [0, 2] {
        connected(0., |lane, rig| {
            let mut f = Fixture::new(rig);
            f.helpers = helpers;
            let (first, second) = (whole(f.fd, 5, 12), head(&mixed_batch(&f), 3));
            let cells = cells_of(&second);
            let mut one = f.reader(7, &first);
            one.cancel = Some(60);
            let mut two = f.reader(8, &second);
            two.after = 20;
            let (result, readers) = f.chains(lane, rig, vec![one, two]);
            assert_eq!(result, Ok(()), "{helpers}");
            let landed = readers[0].sequences.len() as u64;
            assert_eq!(readers[0].sequences, passes(&[(0, landed)]));
            assert!((60..=60 + SENDS).contains(&landed), "{landed} cells");
            assert!(readers[0].acks.is_empty());
            assert_eq!(readers[0].finals.len(), 1);
            let last = &readers[0].finals[0];
            assert_eq!(
                (last.kind, last.request, last.status, last.flags),
                (FINAL, 7, CANCELLED, 0)
            );
            // No cell of the first follows its FINAL, and the second is
            // served in whole.
            assert!(at(7, Saw::Data(landed - 1)) < at(7, Saw::Final(CANCELLED)));
            assert_eq!(readers[1].sequences, passes(&[(0, cells)]));
            assert_eq!(readers[1].acks, [(cells, 0)]);
            assert_eq!(f.reported(), [(7, libc::ECANCELED), (8, 0)]);
            assert_eq!(f.records[0].stage, "read_cancelled");
            assert_eq!((&f.admits[..], f.rechecks.get()), (&[8][..], 1));
            assert_eq!(f.watch(|w| (w.data, w.unclean)), (landed + cells, 0));
            assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
            assert!(!lane.open(7) && !lane.open(8));
        });
    }
    // The first, given up when read admission was revoked meanwhile: the
    // second is not served, and the lane ends as at the first's last ACK.
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        f.admission = false;
        let (first, second) = (whole(f.fd, 5, 12), head(&mixed_batch(&f), 3));
        let mut one = f.reader(7, &first);
        one.cancel = Some(60);
        let mut two = f.reader(8, &second);
        two.after = 20;
        let (result, _) = f.chains(lane, rig, vec![one, two]);
        assert_eq!(result, Err(libc::EACCES));
        assert_eq!(f.reported(), [(7, libc::ECANCELED)]);
        assert_eq!(f.rechecks.get(), 1);
    });
}

/// A second request refused because read admission was revoked, EACCES,
/// ends the lane after its FINAL: once the first's last ACK was acted on,
/// when the first ended as it would alone, or at the first's retry ACK,
/// which is not served.
#[test]
fn a_second_refused_for_revoked_admission_ends_the_lane() {
    for retry in [false, true] {
        connected(0., |lane, rig| {
            let mut f = Fixture::new(rig);
            f.refusals.push((8, libc::EACCES));
            let (first, second) = (whole(f.fd, 5, 12), mixed_batch(&f));
            let mut one = f.reader(7, &first);
            one.delay = 5;
            if retry {
                one.answers = VecDeque::from([(80, BAD)]);
            }
            let mut two = f.reader(8, &second);
            two.after = 100;
            let (result, readers) = f.chains(lane, rig, vec![one, two]);
            assert_eq!(result, Err(libc::EACCES), "{retry}");
            let last = &readers[1].finals[0];
            assert_eq!(
                (readers[1].finals.len(), last.status, last.flags),
                (1, libc::EACCES as u32, REFUSED)
            );
            assert!(readers[1].sequences.is_empty());
            // No suffix after the retry ACK.
            assert_eq!(readers[0].sequences, passes(&[(0, BATCH_MAX)]));
            assert_eq!(f.reads(|r| r.count), 12);
            let stage = if retry {
                assert_eq!(readers[0].acks, [(80, BAD)]);
                (libc::EACCES, "read_successor_refused")
            } else {
                assert_eq!(readers[0].acks, [(BATCH_MAX, 0)]);
                (0, "")
            };
            assert_eq!(f.records.len(), 1);
            let record = &f.records[0];
            assert_eq!((record.id, (record.error, record.stage)), (7, stage));
            // The FINAL's SEND completed before the lane ended.
            assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
        });
    }
}

/// Read admission is checked again when the second request becomes the
/// first. Revoked, it ends the lane with EACCES: the first ended as it
/// would alone, and the second, whose cells may have left, gets no FINAL
/// and is no failed read.
#[test]
fn admission_revoked_when_the_second_becomes_the_first_ends_the_lane() {
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        f.admission = false;
        let (first, second) = (whole(f.fd, 5, 12), whole(f.fd + 1, 9, 12));
        let mut one = f.reader(7, &first);
        one.delay = 2;
        let mut two = f.reader(8, &second);
        two.after = BATCH_MAX - 48;
        let (result, readers) = f.chains(lane, rig, vec![one, two]);
        assert_eq!(result, Err(libc::EACCES));
        assert_eq!(readers[0].acks, [(BATCH_MAX, 0)]);
        assert_eq!(f.reported(), [(7, 0)]);
        assert_eq!((&f.admits[..], f.rechecks.get()), (&[8][..], 1));
        let sent = readers[1].sequences.len() as u64;
        assert!(0 < sent && sent < BATCH_MAX, "{sent}");
        assert!(readers[1].finals.is_empty() && readers[1].acks.is_empty());
    });
}

/// A request the lane cannot serve beside the ones it has ends it: a third
/// open read, which the lane itself refuses, a READ behind a batch, which
/// no client sends, and an ACK of the second before its cells are with the
/// lane. So does an ACK for all of the first's cells that lands, behind a
/// second request, before the lane has them all.
#[test]
fn a_request_or_an_ack_the_two_do_not_expect_ends_the_lane() {
    // A third request, sent while the lane waits for the first's ACK.
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let (first, second) = (whole(f.fd, 5, 3), mixed_batch(&f));
        let mut one = f.reader(7, &first);
        one.mute = true;
        let two = f.reader(8, &second);
        let turns = world(|w| w.turns);
        script(When::Turn(turns + 100), move || {
            sends(|c| c.request(9, &second))
        });
        let (result, readers) = f.chains(lane, rig, vec![one, two]);
        assert_eq!(f.records[0].id, 7);
        assert_eq!(f.outcome(result), (libc::EPROTO, "read_uplink"));
        // Both were served until then.
        assert_eq!(
            readers[0].sequences.len() + readers[1].sequences.len(),
            48 + 77
        );
        assert_eq!(f.admits, [8]);
    });
    // A READ behind a batch is not checked.
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let (first, second) = (whole(f.fd, 5, 12), long_read(&f));
        let (one, two) = (f.reader(7, &first), f.reader(8, &second));
        let (result, _) = f.chains(lane, rig, vec![one, two]);
        assert_eq!(f.records[0].id, 7);
        assert_eq!(f.outcome(result), (libc::EPROTO, "read_uplink"));
        assert!(f.admits.is_empty() && lane.open(8));
    });
    // A retry ACK of the second while the first's cells still leave.
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let (first, second) = (whole(f.fd, 5, 12), mixed_batch(&f));
        let (one, mut two) = (f.reader(7, &first), f.reader(8, &second));
        two.opened = true;
        let turns = world(|w| w.turns);
        script(When::Turn(turns + 3), move || {
            sends(|c| {
                c.request(8, &second);
                c.ack(8, 0, BAD);
            })
        });
        let (result, readers) = f.chains(lane, rig, vec![one, two]);
        assert_eq!(f.records[0].id, 7);
        assert_eq!(f.outcome(result).0, libc::EPROTO);
        assert_eq!(f.admits, [8]);
        assert!(readers[1].sequences.is_empty());
    });
    // The first's last ACK, behind the second's REQUEST, while the first's
    // cells still leave: the lane closed the first, and takes no more of
    // its cells.
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let (first, second) = (whole(f.fd, 5, 12), mixed_batch(&f));
        let (mut one, mut two) = (f.reader(7, &first), f.reader(8, &second));
        (one.mute, two.opened) = (true, true);
        let turns = world(|w| w.turns);
        script(When::Turn(turns + 3), move || {
            sends(|c| {
                c.request(8, &second);
                c.ack(7, BATCH_MAX, 0);
            })
        });
        let (result, readers) = f.chains(lane, rig, vec![one, two]);
        assert_eq!(f.records[0].id, 7);
        assert_eq!(f.outcome(result), (libc::EPROTO, "read_uplink"));
        assert!(!lane.open(7) && readers[1].sequences.is_empty());
    });
}

/// The first's last ACK closes it at the lane, which may then open a
/// request beside the second while that ACK still waits here for the
/// pass's SENDs. The request waits too: it is checked, and becomes the
/// second, once the first ended.
#[test]
fn a_request_behind_the_firsts_last_ack_waits_for_the_first_to_end() {
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let mixed = mixed_batch(&f);
        let requests = [
            batch_of(&[(f.fd, 9, 4096)]),
            head(&mixed, 3),
            whole(f.fd + 1, 3, 2),
        ];
        let mut readers: Vec<_> = (7..)
            .zip(&requests)
            .map(|(id, request)| f.reader(id, request))
            .collect();
        // The test sends each REQUEST, and the first's ACK, itself.
        for reader in &mut readers {
            reader.opened = true;
        }
        readers[0].mute = true;
        opens(lane, 7, &requests[0]);
        rig.hold();
        let turns = world(|w| w.turns);
        let [_, second, third] = requests;
        script(When::Turn(turns + 3), move || {
            sends(|c| c.request(8, &second))
        });
        script(When::Turn(turns + 5), || {
            sends(|c| c.ack(7, 1, 0));
            READERS.with_borrow_mut(|readers| readers[0].done = true);
        });
        script(When::Turn(turns + 7), move || {
            sends(|c| c.request(9, &third))
        });
        let wire = Arc::clone(&rig.wire);
        script(When::Turn(turns + 60), move || release(&wire));
        let tx = f.tx(7, &requests[0]);
        let (result, readers) = f.drives(lane, rig, readers, tx);
        assert_eq!(result, Ok(()));
        assert!(world(|w| w.turns) >= turns + 60);
        assert_eq!(f.reported(), [(7, 0), (8, 0), (9, 0)]);
        // The third was checked only once the first had ended.
        assert_eq!((&f.admits[..], f.rechecks.get()), (&[8, 9][..], 2));
        assert_eq!(successors(&f.records[0]).0, 1);
        assert_eq!(successors(&f.records[1]).0, 1);
        for (reader, cells) in readers.iter().zip([1, 3, 32]) {
            assert_eq!(reader.sequences, passes(&[(0, cells)]));
        }
        assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
    });
}

/// A request that lands while the lane refuses the one before it, which
/// an idle lane took, is not lost: the lane hands it out next, and it is
/// served as an idle lane's.
#[test]
fn a_request_that_lands_during_a_refusal_is_served_next() {
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let (first, second) = (mixed_batch(&f), whole(f.fd, 5, 3));
        opens(lane, 7, &first);
        // The refusal's FINAL waits on the wire while the request lands.
        rig.hold();
        let turns = world(|w| w.turns);
        script(When::Turn(turns + 3), move || {
            sends(|c| c.request(8, &second))
        });
        let wire = Arc::clone(&rig.wire);
        script(When::Turn(turns + 20), move || release(&wire));
        assert_eq!(refuse(lane, 7, libc::ENOENT), Ok(()));
        assert!(world(|w| w.turns) >= turns + 20);
        assert!(!lane.open(7) && lane.open(8));
        let cells = received();
        assert_eq!(cells.len(), 1);
        assert_eq!(
            (cells[0].0.kind, cells[0].0.request, cells[0].0.flags),
            (FINAL, 7, REFUSED)
        );
        let event = Event::Request {
            id: 8,
            request: second,
        };
        assert_eq!(lane.poll(), Ok(Some(event)));
        f.watches(rig);
        let (reader, tx) = (f.reader(8, &second), f.tx(8, &second));
        let (result, reader) = f.answers(lane, rig, reader, tx);
        assert_eq!(result, Ok(()));
        assert_eq!(reader.sequences, passes(&[(0, 48)]));
        assert_eq!(f.reported(), [(8, 0)]);
        assert!(f.admits.is_empty());
        assert_eq!(f.watch(|w| (w.data, w.unclean)), (48, 0));
        assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
    });
}

/// An ACK of the second request that lands before the first's does waits
/// until the second is the first: the requests still end in order.
#[test]
fn an_early_ack_of_the_second_waits_until_it_is_the_first() {
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let (first, second) = (whole(f.fd, 5, 12), head(&mixed_batch(&f), 3));
        let mut one = f.reader(7, &first);
        one.delay = 300;
        let mut two = f.reader(8, &second);
        (two.after, two.eager) = (BATCH_MAX - 48, true);
        let (result, readers) = f.chains(lane, rig, vec![one, two]);
        assert_eq!(result, Ok(()));
        assert!(at(8, Saw::Ack(3, 0)) < at(7, Saw::Ack(BATCH_MAX, 0)));
        assert_eq!(readers[1].sequences, passes(&[(0, 3)]));
        assert_eq!(f.reported(), [(7, 0), (8, 0)]);
        assert_eq!(f.rechecks.get(), 1);
        assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
    });
}

/// A stop, and a deadline, end a lane with two requests open, and the
/// failure is the first's. On a held wire the two hold three groups' cells
/// between them: the first's in flight and the second's first two groups
/// queued behind them, with no part read for a fourth group. On an open
/// one every cell of the second left without the first's ACK. The lane is
/// told to end once the reads are that far.
#[test]
fn a_lane_with_two_requests_open_ends_with_one_failure() {
    for helpers in [0, 2] {
        for (stop, expected) in [(true, libc::EINTR), (false, libc::ETIMEDOUT)] {
            connected(0., |lane, rig| {
                let holders = lane.holders();
                let mut f = Fixture::new(rig);
                f.helpers = helpers;
                let (first, second) = (whole(f.fd, 5, 3), whole(f.fd + 1, 9, 12));
                let mut one = f.reader(7, &first);
                one.mute = true;
                let two = f.reader(8, &second);
                rig.hold();
                let queued = lane.probe();
                let held = move || (queued(7).2, queued(8).2) == (Some(48), Some(HELD as u64 - 48));
                let late = once(held, move || {
                    world(|w| match stop {
                        true => w.stopped = true,
                        false => w.tick = 1.,
                    })
                });
                let (result, readers) = f.chains(lane, rig, vec![one, two]);
                assert!(
                    !late.get(),
                    "{helpers} {stop}: three groups within {STALL:?}"
                );
                assert_eq!(f.records[0].id, 7);
                assert_eq!(
                    f.outcome(result),
                    (expected, "read_send_completion"),
                    "{helpers} {stop}"
                );
                assert_eq!(f.admits, [8]);
                assert_eq!((lane.in_flight(), lane.unsent()), (48, HELD - 48));
                assert_eq!((lane.owed(7), lane.owed(8)), (48, HELD - 48));
                assert_eq!(lane.pool().free(), IDLE - HELD);
                assert!(readers.iter().all(|reader| reader.sequences.is_empty()));
                f.settled(lane, holders);
                assert_eq!(f.reads(|r| r.count), 9);
                release(&rig.wire);
            });
        }
        connected(0., |lane, rig| {
            let mut f = Fixture::new(rig);
            f.helpers = helpers;
            let (first, second) = (whole(f.fd, 5, 12), whole(f.fd + 1, 9, 12));
            let mut one = f.reader(7, &first);
            one.mute = true;
            let two = f.reader(8, &second);
            let sent = || {
                READERS.with_borrow(|readers| {
                    let sent = |reader: &Reader| reader.sequences.len() as u64 == BATCH_MAX;
                    readers.len() == 2 && readers.iter().all(sent)
                })
            };
            let late = once(sent, || world(|w| w.stopped = true));
            let (result, readers) = f.chains(lane, rig, vec![one, two]);
            assert!(!late.get(), "{helpers}: both batches sent within {STALL:?}");
            assert_eq!(f.records[0].id, 7);
            assert_eq!(f.outcome(result), (libc::EINTR, "read_uplink"));
            assert_eq!(readers[0].sequences, passes(&[(0, BATCH_MAX)]));
            assert_eq!(readers[1].sequences, passes(&[(0, BATCH_MAX)]));
            assert!(readers[1].acks.is_empty() && lane.open(8));
            assert_eq!(f.reads(|r| r.count), 24);
            assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
        });
    }
}

/// A part of the second request whose pread fails ends the lane while the
/// first is still the first: the cells before it are sent and complete,
/// and the failure is reported for the first, at the second's stage.
#[test]
fn a_failed_pread_of_the_second_ends_the_lane() {
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        // The second's second part.
        f.reads(|r| r.fail = 12 + 2);
        let (first, second) = (whole(f.fd, 5, 12), whole(f.fd + 1, 9, 12));
        let mut one = f.reader(7, &first);
        one.delay = 300;
        let mut two = f.reader(8, &second);
        two.after = BATCH_MAX - 48;
        let (result, readers) = f.chains(lane, rig, vec![one, two]);
        assert_eq!(f.records[0].id, 7);
        assert_eq!(f.outcome(result), (libc::EIO, "read_successor_prepare"));
        assert_eq!(f.reads(|r| r.count), 14);
        assert_eq!(f.watch(|w| w.data), BATCH_MAX + 16);
        assert!(readers[0].acks.is_empty() && readers[1].sequences.len() <= 16);
        assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
    });
}

/// Each request's SENDs have their own deadline, from when its cells were
/// queued with none of its own on their way. Cells of the second that are
/// queued while the first's last are still in flight are not late because
/// the first's were queued long before.
#[test]
fn each_requests_sends_have_their_own_deadline() {
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        // The second's checks end 9 s after the first's cells were queued.
        f.checks = 9.;
        let (first, second) = (whole(f.fd, 5, 3), mixed_batch(&f));
        let mut one = f.reader(7, &first);
        one.delay = 5 * CHECK_POLLS;
        let mut two = f.reader(8, &second);
        two.after = 16;
        // The second's cells wait on the wire through 2 s more and two of
        // the lane's checks: 11 s after the first's were queued, which
        // completed, and 2 s after their own.
        rig.wire.tap(|end, bytes| {
            let request = u64::from_be_bytes(bytes[16..24].try_into().unwrap());
            if end == 1 && request == 8 {
                Fate::Hold
            } else {
                Fate::Deliver
            }
        });
        let turns = world(|w| w.turns);
        script(When::Turn(turns + 100), || world(|w| w.now += 2.));
        let wire = Arc::clone(&rig.wire);
        script(When::Turn(turns + 3 * CHECK_POLLS), move || release(&wire));
        let (result, readers) = f.chains(lane, rig, vec![one, two]);
        assert_eq!(result, Ok(()));
        assert!(world(|w| (w.turns, w.now)) >= (turns + 3 * CHECK_POLLS, 111.));
        assert!(at(8, Saw::Request) < at(7, Saw::Data(47)));
        assert_eq!(readers[1].sequences, passes(&[(0, 77)]));
        assert_eq!(f.reported(), [(7, 0), (8, 0)]);
        assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
    });
}

/// Protocol 34 stream READ successor: a second 24 MiB READ arriving while the
/// first READ finishes draining is admitted at once, prepares Group 0 (3 MiB
/// = 48 cells) in parallel with helpers, queues it behind READ 7's last cell
/// while that cell is on its way, and streams its cells immediately behind
/// that cell before the first READ's closing ACK. Ordinary read telemetry
/// records `successors`, `successors_ready`, and `boundary_ns` identically to
/// batches. The wire holds READ 7's last cell until READ 8's Group 0 is
/// queued, and the client sends READ 7's ACK once that group landed: helpers
/// that are slow to start then change neither. For a lane that queued
/// Group 0 only once READ 7's SENDs completed, the wire stays held until
/// STALL and the test fails.
#[test]
fn a_second_stream_read_pre_prepares_and_follows_before_first_ack() {
    for helpers in [0, 2] {
        connected(0., |lane, rig| {
            let mut f = Fixture::new(rig);
            f.helpers = helpers;
            let first = read_of(f.fd, 0, 24 * MIB);
            let second = read_of(f.fd, 24 * MIB, 24 * MIB);
            let mut one = f.reader(7, &first);
            one.mute = true;
            let mut two = f.reader(8, &second);
            // Staged once at most 4 banks (192 cells) remain in READ 7.
            two.after = WINDOW - 4 * GROUP as u64;
            f.watch(|w| w.hold = Some((7, WINDOW - 1)));
            let (queued, wire) = (lane.probe(), Arc::clone(&rig.wire));
            let group = move || queued(8).2 >= Some(GROUP as u64);
            let queues = once(group, move || wire.release());
            let landed = || {
                READERS.with_borrow(|r| r.get(1).is_some_and(|two| two.sequences.len() >= GROUP))
            };
            let answers =
                || READERS.with_borrow_mut(|r| r.iter_mut().for_each(|reader| reader.mute = false));
            let lands = once(landed, answers);
            let (result, readers) = f.chains(lane, rig, vec![one, two]);
            assert!(
                !queues.get(),
                "{helpers}: READ 8's group queued within {STALL:?}"
            );
            assert!(
                !lands.get(),
                "{helpers}: READ 8's group landed within {STALL:?}"
            );
            assert_eq!(result, Ok(()), "{helpers}");
            assert_eq!(readers[0].sequences, passes(&[(0, WINDOW)]));
            assert_eq!(readers[1].sequences, passes(&[(0, WINDOW)]));
            assert_eq!(readers[0].acks, [(WINDOW, 0)]);
            assert_eq!(readers[1].acks, [(WINDOW, 0)]);
            assert!(at(8, Saw::Request) < at(7, Saw::Data(WINDOW - 1)));
            assert!(at(7, Saw::Data(WINDOW - 1)) < at(8, Saw::Data(0)));
            // Group 0 of READ 8 landed before READ 7's closing ACK.
            assert!(at(8, Saw::Data(GROUP as u64 - 1)) < at(7, Saw::Ack(WINDOW, 0)));
            assert_eq!(f.reported(), [(7, 0), (8, 0)]);
            assert!(!f.records[0].batch && !f.records[1].batch);
            assert_eq!((&f.admits[..], f.rechecks.get()), (&[8][..], 1));
            assert_eq!(successors(&f.records[0]), (1, 1, 0));
            assert_eq!(f.records[0].phases.boundary_ns, 0);
            assert_eq!(successors(&f.records[1]), (0, 0, 0));
            assert_eq!(f.reads(|r| r.count), 48);
            assert_eq!(f.watch(|w| (w.data, w.unclean)), (2 * WINDOW, 0));
            assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
            assert!(!lane.open(7) && !lane.open(8));
        });
    }
    // A successor READ arriving after READ 7's SENDs completed records
    // boundary_ns > 0 and successors = (1, 0, 0) on rdma_kind=ordinary.
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let first = read_of(f.fd, 0, 6 * MIB);
        let second = read_of(f.fd, 6 * MIB, 3 * MIB);
        let mut one = f.reader(7, &first);
        one.delay = 40;
        let mut two = f.reader(8, &second);
        two.opened = true;
        let turns = world(|w| w.turns);
        script(When::Turn(turns + 20), move || {
            sends(|c| c.request(8, &second))
        });
        let (result, readers) = f.chains(lane, rig, vec![one, two]);
        assert_eq!(result, Ok(()));
        assert_eq!(readers[0].sequences, passes(&[(0, 96)]));
        assert_eq!(readers[1].sequences, passes(&[(0, 48)]));
        assert!(!f.records[0].batch);
        assert_eq!(successors(&f.records[0]), (1, 0, 0));
        assert!(f.records[0].phases.boundary_ns > 0);
        assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
    });
}

/// Edge cases for Protocol 34 stream READ successors:
/// - Retry on READ #N while READ #N+1 is already admitted and streaming.
/// - Client CANCEL of READ #N+1 while queued/preparing records
///   `successors_abandoned == 1` and `batch: false` on the cancelled record.
/// - Refusal (`EIO`, e.g. past EOF) on READ #N+1 emits FINAL(REFUSED) after
///   READ #N's last cell and lets READ #N finish cleanly.
/// - Revoked admission (`EACCES`) on READ #N+1 during multi-window READ #N's
///   Window 0 ends the lane before Window 1 starts.
/// - Multi-window READ #N+1 (`> WINDOW`) stops at its first window (`384`)
///   until its own window ACK arrives.
#[test]
fn stream_read_successor_handles_retry_cancel_refusal_and_multi_window() {
    // 1. Retry on READ 7 keeps READ 8 without resending READ 8's cells.
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let (first, second) = (read_of(f.fd, 0, 24 * MIB), read_of(f.fd, 24 * MIB, 6 * MIB));
        let mut one = f.reader(7, &first);
        one.answers = VecDeque::from([(WINDOW - GROUP as u64, BAD)]);
        one.delay = 3;
        let mut two = f.reader(8, &second);
        two.after = WINDOW - 4 * GROUP as u64;
        let (result, readers) = f.chains(lane, rig, vec![one, two]);
        assert_eq!(result, Ok(()));
        assert_eq!(
            readers[0].sequences,
            passes(&[(0, WINDOW), (WINDOW - GROUP as u64, WINDOW)])
        );
        assert_eq!(readers[0].acks, [(WINDOW - GROUP as u64, BAD), (WINDOW, 0)]);
        assert_eq!(readers[1].sequences, passes(&[(0, 96)]));
        assert_eq!(readers[1].acks, [(96, 0)]);
        assert_eq!(successors(&f.records[0]), (1, 1, 0));
        assert_eq!(f.reads(|r| r.count), 24 + 3 + 6);
        assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
    });

    // 2. CANCEL(8) while READ 8 is admitted in `next` abandons it cleanly,
    // reports `batch: false`, increments `successors_abandoned`, and lets
    // READ 7 finish.
    for helpers in [0, 2] {
        connected(0., |lane, rig| {
            let mut f = Fixture::new(rig);
            f.helpers = helpers;
            let (first, second) = (
                read_of(f.fd, 0, 24 * MIB),
                read_of(f.fd, 24 * MIB, 24 * MIB),
            );
            let mut one = f.reader(7, &first);
            one.delay = 50;
            let mut two = f.reader(8, &second);
            two.after = WINDOW - 4 * GROUP as u64;
            two.cancel = Some(0);
            let (result, readers) = f.chains(lane, rig, vec![one, two]);
            assert_eq!(result, Ok(()), "{helpers}");
            assert_eq!(readers[0].sequences, passes(&[(0, WINDOW)]));
            assert_eq!(readers[0].acks, [(WINDOW, 0)]);
            assert_eq!(readers[1].finals.len(), 1);
            assert_eq!(
                (readers[1].finals[0].status, readers[1].finals[0].flags),
                (CANCELLED, 0)
            );
            assert_eq!(f.reported(), [(8, libc::ECANCELED), (7, 0)]);
            assert!(!f.records[0].batch && !f.records[1].batch);
            assert_eq!(successors(&f.records[1]), (1, 0, 1));
            assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
        });
    }

    // 3. Refusal (EIO, e.g. past EOF) on READ 8 emits FINAL(EIO, REFUSED)
    // behind READ 7's cells; READ 7 succeeds and the lane stays usable.
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        f.refusals.push((8, libc::EIO));
        let (first, second) = (read_of(f.fd, 0, 24 * MIB), read_of(f.fd, 24 * MIB, 3 * MIB));
        let mut one = f.reader(7, &first);
        one.delay = 50;
        let mut two = f.reader(8, &second);
        two.after = WINDOW - 4 * GROUP as u64;
        let (result, readers) = f.chains(lane, rig, vec![one, two]);
        assert_eq!(result, Ok(()));
        assert_eq!(readers[0].sequences, passes(&[(0, WINDOW)]));
        assert_eq!(readers[0].acks, [(WINDOW, 0)]);
        assert!(readers[1].sequences.is_empty());
        assert_eq!(readers[1].finals.len(), 1);
        assert_eq!(
            (readers[1].finals[0].status, readers[1].finals[0].flags),
            (libc::EIO as u32, REFUSED)
        );
        assert!(at(7, Saw::Data(WINDOW - 1)) < at(8, Saw::Final(libc::EIO as u32)));
        assert_eq!(f.reported(), [(7, 0)]);
        assert_eq!(successors(&f.records[0]), (0, 0, 0));
        assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
    });

    // 4. Revoked admission (EACCES) on READ 8 during multi-window READ 7's
    // Window 0 ends the lane before Window 1 starts.
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        f.refusals.push((8, libc::EACCES));
        let first = read_of(f.fd, 0, 27 * MIB);
        let second = read_of(f.fd, 27 * MIB, 3 * MIB);
        let (one, mut two) = (f.reader(7, &first), f.reader(8, &second));
        two.after = 100;
        let (result, readers) = f.chains(lane, rig, vec![one, two]);
        assert_eq!(result, Err(libc::EACCES));
        assert_eq!(readers[0].sequences, passes(&[(0, WINDOW)]));
        assert_eq!(readers[0].acks, [(WINDOW, 0)]);
        assert_eq!(readers[1].finals.len(), 1);
        assert_eq!(
            (readers[1].finals[0].status, readers[1].finals[0].flags),
            (libc::EACCES as u32, REFUSED)
        );
        assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
    });

    // 5. Multi-window successor READ 8 (27 MiB = 432 cells > 384 WINDOW)
    // caps pre-streaming to its first window (384) and sends cells 384..432
    // only after its first window ACK arrives.
    connected(0., |lane, rig| {
        let mut f = Fixture::new(rig);
        let (first, second) = (read_of(f.fd, 0, 6 * MIB), read_of(f.fd, 6 * MIB, 27 * MIB));
        let mut one = f.reader(7, &first);
        one.delay = 250;
        let mut two = f.reader(8, &second);
        two.after = 48;
        two.eager = true;
        let (result, readers) = f.chains(lane, rig, vec![one, two]);
        assert_eq!(result, Ok(()));
        assert_eq!(readers[0].sequences, passes(&[(0, 96)]));
        assert_eq!(readers[1].sequences, passes(&[(0, 432)]));
        assert_eq!(readers[1].acks, [(WINDOW, 0), (432, 0)]);
        assert!(at(8, Saw::Ack(WINDOW, 0)) < at(8, Saw::Data(WINDOW)));
        assert_eq!(f.reported(), [(7, 0), (8, 0)]);
        assert_eq!(successors(&f.records[0]), (1, 1, 0));
        assert_eq!((lane.in_flight(), lane.pool().free()), (0, IDLE));
    });
}
