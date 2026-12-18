//! Bounded demand read concurrency. The volume executor prepares files; each
//! physical lane has one foreground owner and its existing separate stream
//! worker. Completion retires fences without returning to the volume executor.
//!
//! FSKit delivers reads one at a time on its serial queue, so whatever the
//! read entry costs there caps every read. A read therefore only joins the
//! intake there. Reads that arrive within INTAKE_BATCH of the first, with no
//! volume job queued between them, form a batch, which one drain job on the
//! executor starts in arrival order: a read wakes the executor only when it
//! begins a batch. While reads come faster than INTAKE_LINGER apart, the
//! user's small-reads switch is on and no counted job is queued, the drain
//! spins that long for the next one before it ends, so steady reads find it
//! awake and wake nothing.
use super::*;
use crate::{
    file_record::Data as Record, lanes, read_trace, reader::read_operations,
    volume::backend::Projection,
};
use std::{
    collections::VecDeque,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, AtomicUsize, Ordering},
    },
};

const LANES: usize = protocol::TLShareMaximumReadLanes as usize;
/// An idle lane with pending jobs is armed: its FIFO waits for the rest of the
/// executor burst, then dispatches like any ready head.
#[derive(Default)]
struct Lane {
    busy: bool,
    pending: VecDeque<Box<LaneJob>>,
    /// State::starts when this lane armed.
    armed: u64,
}
#[derive(Default)]
pub(super) struct State {
    scan: crate::kernel_advice::Scan,
    /// The time the scan reads for every callback, once a test pinned it
    /// (RotorFSVolumePinScanClock); None reads the real clock.
    scan_clock: Option<Instant>,
    active: usize,
    active_files: BTreeMap<u64, usize>,
    pub(super) failed: bool,
    family: Option<Arc<read_operations::DemandFamily>>,
    lanes: [Lane; LANES],
    /// The file and byte range of each read admitted and not yet replied,
    /// which hold back the writes that conflict with it (read_conflict).
    ranges: Vec<(u64, u64, u64)>,
    /// Reads in the intake that their batch's drain has not started. Only
    /// RotorFSVolumeReadAsync and a parked read's release (release_parked)
    /// add one and only a drain takes one, always through start(); nothing
    /// drops a waiting read.
    scheduled: usize,
    /// Reads that met a failed session while a lost link's hold holds the
    /// volume (Core::hold_for_lane_loss), oldest first: each still counts
    /// as admitted, its range included, and its reply waits for the hold's
    /// end, which runs it again on a session that resumed or answers it
    /// from the failed one (release_parked).
    pub(super) parked: Vec<Input>,
    /// Reads a drain has started; ages each armed lane.
    starts: u64,
    /// Latest read callback, for the arrival-gap profile.
    arrival: Option<Instant>,
    /// Preads with unfinished callbacks, oldest first; see Pread.
    preads: Vec<Pread>,
    ranks: u64,
    /// Reads waiting for their batch's drain, in arrival order, each with
    /// its batch.
    intake: VecDeque<(u64, Input)>,
    /// The newest batch, whose drain is queued on the executor or running
    /// there while `open`.
    batch: u64,
    /// The newest batch still takes reads: its drain has not ended.
    open: bool,
    /// Core::jobs when the newest batch began: a job queued since closes it.
    batch_jobs: u64,
    /// When the newest batch began: it takes no read INTAKE_BATCH later.
    batch_began: Option<Instant>,
    /// The time every read arrives at for its batch, once a test pinned it
    /// (RotorFSVolumePinIntakeClock); None reads the real clock.
    intake_clock: Option<Instant>,
}
/// One pread's callbacks: contiguous callbacks of one file admitted while
/// earlier ones are unfinished. FSKit returns a pread only after all of its
/// callbacks reply, copying each pread in turn, so lanes serve older preads
/// first: finished preads then overlap later transfers instead of all
/// finishing together. A rank spans at most PREAD_SPAN, so a stream that
/// always has callbacks in flight still yields to newer preads.
struct Pread {
    key: Option<u64>,
    start: u64,
    next: u64,
    rank: u64,
    open: usize,
}
const PREAD_SPAN: u64 = 64 << 20;
impl State {
    /// The ranges of `file`'s reads in flight.
    pub(super) fn ranges(&self, file: u64) -> impl Iterator<Item = (u64, u64)> + '_ {
        self.ranges
            .iter()
            .filter(move |range| range.0 == file)
            .map(|range| (range.1, range.2))
    }
    fn rank(&mut self, key: Option<u64>, offset: u64, length: usize) -> u64 {
        if let Some(pread) = self.preads.iter_mut().find(|p| {
            p.open != 0 && p.key == key && p.next == offset && p.next - p.start < PREAD_SPAN
        }) {
            pread.next += length as u64;
            pread.open += 1;
            return pread.rank;
        }
        self.preads.retain(|p| p.open != 0);
        self.ranks += 1;
        self.preads.push(Pread {
            key,
            start: offset,
            next: offset + length as u64,
            rank: self.ranks,
            open: 1,
        });
        self.ranks
    }
    fn finish(&mut self, rank: u64) {
        if let Some(pread) = self.preads.iter_mut().find(|p| p.rank == rank) {
            pread.open -= 1;
        }
    }
}
/// A read's reply as native moved it in (RotorFSVolumeReply): two words
/// Rust holds without reading them, until `answer` moves them out again.
#[repr(C)]
pub struct Reply {
    words: [*mut c_void; 2],
}

core_layout! {
    RotorFSVolumeReply(Reply): size 16, align 8 {
        words: 0,
    }
}

pub(super) struct Input {
    item: Object,
    buffer: Object,
    /// Taken exactly once, by whichever path answers the read.
    reply: Option<Reply>,
    key: Option<u64>,
    offset: i64,
    wanted: usize,
    submitted: Instant,
    /// Timeline identity of this callback.
    trace: u64,
}
impl Input {
    /// The read's place in State::ranges: its file `key` and byte range.
    fn range(&self, key: u64) -> (u64, u64, u64) {
        let start = self.offset.max(0) as u64;
        (key, start, start.saturating_add(self.wanted as u64))
    }
}
/// What answers a request: its error, and its reply until it is taken.
struct Answer {
    error: Option<Failure>,
    reply: Option<Reply>,
}
/// A read's answer, built while its range holds back conflicting writes and
/// sent once it retired: the reply, the result native built (+1) or null,
/// and the error.
struct Completion {
    reply: Option<Reply>,
    result: *mut c_void,
    error: Option<Failure>,
}
struct Request {
    core: *const Core,
    input: Input,
    prepared: backend::PreparedRead,
    family: Arc<read_operations::DemandFamily>,
    /// The retained buffer's bytes, which the lanes write while the request
    /// holds the buffer: until the last lane job and the reply drop it.
    output: *mut u8,
    /// Fragments neither delivered nor ended undelivered: whichever brings
    /// this to zero replies, exactly once.
    remaining: AtomicUsize,
    /// Fragments whose lane job has not ended, plus a verified reply whose
    /// result is not yet built: the last retires `active`, so a barrier on
    /// `active` also covers the request's result.
    lanes: AtomicUsize,
    answer: Mutex<Answer>,
    policy: crate::reader::policy::Policy,
    prefetched: AtomicU64,
    started: Instant,
    /// Its pread's rank among lanes' queued jobs; zero before admission.
    rank: AtomicU64,
}
struct LaneJob {
    request: Arc<Request>,
    index: usize,
    parts: Vec<(u64, usize, usize)>,
}
/// At most one submitted successor crosses executors. Its jobs retain every
/// native input/fence/family; Pending contains no borrowed native/Rust state.
struct LaneWork {
    jobs: Vec<LaneJob>,
    pending: Option<crate::reader::read_operations::Pending>,
}
impl LaneWork {
    fn single(job: LaneJob) -> Box<Self> {
        Box::new(Self {
            jobs: vec![job],
            pending: None,
        })
    }
}
struct ReplyJob {
    core: *const Core,
    input: Input,
    file: Option<Object>,
    amount: usize,
    error: Option<Failure>,
}
impl Core {
    /// No condition borrow or reader monitor survives this wait. All foreground
    /// completions run on independent workers and can always retire their fence.
    /// Armed lanes dispatch first: their admitted jobs count as active.
    pub(super) unsafe fn wait_reads(&self) {
        // SAFETY: serial executor with no condition held, as for the wait.
        unsafe { dispatch_armed(self, true) };
        let mut held = self.lock();
        // SAFETY: condition held at every observation, no borrow across wait.
        while unsafe { self.state(|s| s.reads.active != 0) } {
            held = self.wait_retirement(held);
        }
        drop(held);
    }
    /// Only admitted read requests contribute, independently of write/metadata
    /// fences (which include this job and later jobs waiting on the executor).
    pub(super) unsafe fn wait_file_reads(&self, keys: &BTreeSet<u64>) {
        // SAFETY: serial executor with no condition held, as for the wait.
        unsafe { dispatch_armed(self, true) };
        let mut held = self.lock();
        // SAFETY: condition held at each observation, no borrow across wait.
        while unsafe {
            self.state(|s| {
                keys.iter()
                    .any(|key| s.reads.active_files.contains_key(key))
            })
        } {
            held = self.wait_retirement(held);
        }
        drop(held);
    }
    pub(super) unsafe fn wait_file_read(&self, key: u64) {
        // SAFETY: forwards the same unlocked caller/independent retirement contract.
        unsafe { self.wait_file_reads(&BTreeSet::from([key])) };
    }
}

/// The FSKit result for `amount` bytes of `file` read, made while its range
/// still holds back conflicting writes; null for a failed read.
unsafe fn result(
    core: &Core,
    file: Option<&Object>,
    amount: usize,
    error: Option<Failure>,
) -> *mut c_void {
    match file {
        Some(file) if error.is_none() => {
            // SAFETY: the retained file's projection takes the condition;
            // native builds the result from the copied values.
            unsafe {
                let projection = core.projection(file.pointer, ptr::null_mut());
                (core.io.read_result)(&projection, amount)
            }
        }
        _ => ptr::null_mut(),
    }
}

/// Answers a read once its fences retired: native moves the reply out and
/// takes the result. No owner lock is held; the reply may reenter.
unsafe fn answer(core: &Core, completion: Completion) {
    let mut reply = completion.reply.expect("a read is answered once");
    // SAFETY: the reply native moved in, moved out exactly once here, and the
    // result's +1, which native adopts.
    unsafe {
        (core.io.read_reply)(
            ptr::from_mut(&mut reply).cast(),
            completion.result,
            native_failure(completion.error),
        )
    };
}

unsafe fn reply(
    core: &Core,
    mut input: Input,
    file: Option<Object>,
    amount: usize,
    error: Option<Failure>,
    active: bool,
) {
    // SAFETY: result construction borrows retained objects while the read's
    // range still holds back conflicting writes.
    let result = unsafe { result(core, file.as_ref(), amount, error) };
    // SAFETY: this completion has no remaining output borrower.
    unsafe { retire(core, &[(&input, true, active, 0)]) };
    let completion = Completion {
        reply: input.reply.take(),
        result,
        error,
    };
    // SAFETY: fences retired; no owner lock is held.
    unsafe { answer(core, completion) };
}

/// All result snapshots are constructed before collective fence retirement.
/// Callbacks are invoked by the caller only after this entire operation returns.
/// Per input: a reply retires its fence, operation and pread rank (`fence`;
/// a zero rank has none); the last of an admitted request's lane ends and
/// its verified reply retires it from `active`, after the request's result
/// is built.
unsafe fn retire(core: &Core, inputs: &[(&Input, bool, bool, u64)]) {
    let mut held = core.lock();
    let active = inputs.iter().filter(|input| input.2).count();
    // SAFETY: condition serializes final retirement against failed admission.
    let terminal = unsafe {
        core.state(|s| {
            (active != 0 && s.reads.active == active && s.reads.failed)
                .then(|| s.reads.family.clone().expect("active failed family"))
        })
    };
    if let Some(family) = terminal {
        // Failed admission is closed under the same condition, so active stays
        // unchanged while the final owners retire the transport outside this lock.
        drop(held);
        // SAFETY: this election proves all actual borrowers returned and failed
        // admission is closed. The family takes primary→child monitors (waiting
        // any metadata transaction), invalidates callback-held watch leases,
        // then finishes terminal cleanup BEFORE counters/fences and callbacks.
        unsafe { family.retire_failed() };
        held = core.lock();
    }
    // SAFETY: same condition as write admission. Retire before reentrant reply.
    let retired_family = unsafe {
        core.state(|s| {
            for &(input, fence, active, rank) in inputs {
                if rank != 0 {
                    s.reads.finish(rank);
                }
                if fence {
                    if let Some(key) = input.key {
                        let range = input.range(key);
                        let at = s
                            .reads
                            .ranges
                            .iter()
                            .position(|r| *r == range)
                            .expect("admitted read range");
                        s.reads.ranges.swap_remove(at);
                    }
                    s.operations -= 1;
                }
                if active {
                    s.reads.active -= 1;
                    if let Some(key) = input.key {
                        let count = s
                            .reads
                            .active_files
                            .get_mut(&key)
                            .expect("active read file");
                        *count -= 1;
                        if *count == 0 {
                            s.reads.active_files.remove(&key);
                        }
                    }
                }
            }
            if active != 0 && s.reads.active == 0 {
                s.reads.failed = false;
                return s.reads.family.take();
            }
            None
        })
    };
    core.notify();
    drop(held);
    // A final family release may retire a deferred watch failure and join DMA.
    // Never rely on another incidental Arc to keep that work outside this lock.
    drop(retired_family);
}

/// Preparation runs on the serial volume executor. Even an immediate result
/// must retire and invoke on a read worker so its callback can reenter metadata.
unsafe fn queue_reply(
    core: &Core,
    input: Input,
    file: Option<Object>,
    amount: usize,
    error: Option<Failure>,
) {
    let job = Box::new(ReplyJob {
        core,
        input,
        file,
        amount,
        error,
    });
    // SAFETY: the worker consumes the owned job and retains the volume/core.
    unsafe { core.submit_read(run_reply, Box::into_raw(job).cast()) };
}

unsafe extern "C" fn run_reply(context: *mut c_void) {
    // SAFETY: the worker consumes one owned job, retaining volume through return.
    let job = unsafe { Box::from_raw(context.cast::<ReplyJob>()) };
    let ReplyJob {
        core,
        input,
        file,
        amount,
        error,
    } = *job;
    // SAFETY: the worker retains core; the job owns every native input.
    unsafe { reply(&*core, input, file, amount, error, false) };
}

/// Answers a callback that no lane carried with `error`. The timeline records
/// the rejection with its errno, so a callback with a SUBMIT and no ADMIT
/// shows why it ended.
unsafe fn reject(core: &Core, input: Input, error: Failure) {
    read_trace::record(read_trace::REJECT, input.trace, error.code() as u64);
    // SAFETY: no lane job holds the input; the reply owns it.
    unsafe { queue_reply(core, input, None, 0, Some(error)) };
}

/// Answers a callback that met the failed session with `error`, unless a
/// lost link's hold holds the volume: then it waits, still admitted, for
/// the hold's end (release_parked). `family` is the demand family it met
/// failed, if any.
unsafe fn park_or_reject(
    core: &Core,
    input: Input,
    error: Failure,
    family: Option<&read_operations::DemandFamily>,
) {
    let held = core.lock();
    // SAFETY: condition held; the read joins the parked reads under the
    // same hold whose end takes them.
    let input = unsafe {
        if core.hold_for_lane_loss(family) {
            core.state(|s| s.reads.parked.push(input));
            None
        } else {
            Some(input)
        }
    };
    drop(held);
    if let Some(input) = input {
        // SAFETY: no lane job holds the input; the reply owns it.
        unsafe { reject(core, input, error) };
    }
}

/// Keeps an admitted read that met the failed session for the hold's end
/// while a lost link's hold holds the volume: its reply moves from
/// `completion` to a new input of the same callback, and its admission
/// stays, so the caller retires the request without its fence. False, and
/// nothing moved, otherwise.
unsafe fn park(core: &Core, request: &Request, completion: &mut Completion) -> bool {
    let input = &request.input;
    let held = core.lock();
    // SAFETY: condition held, as for park_or_reject; the request retains
    // the item and buffer the new input keeps again.
    let parked = unsafe { core.hold_for_lane_loss(Some(&request.family)) };
    if parked {
        let kept = Input {
            // SAFETY: the request retains both objects through this call.
            item: unsafe { core.keep(input.item.pointer) },
            // SAFETY: as above.
            buffer: unsafe { core.keep(input.buffer.pointer) },
            reply: completion.reply.take(),
            key: input.key,
            offset: input.offset,
            wanted: input.wanted,
            submitted: input.submitted,
            trace: input.trace,
        };
        // SAFETY: condition held.
        unsafe { core.state(|s| s.reads.parked.push(kept)) };
    }
    drop(held);
    parked
}

/// The end of a lost link's hold for the reads it kept: they start again,
/// in the order they met the failed session, on a session that resumed the
/// volume, and a stopping volume or a session still failed answers them
/// EIO, as at any interruption.
pub(super) unsafe fn release_parked(core: &Core, parked: Vec<Input>) {
    if parked.is_empty() {
        return;
    }
    let count = parked.len();
    let jobs = core.jobs.load(Ordering::Acquire);
    let held = core.lock();
    // SAFETY: condition held; the reads begin a batch of their own, still
    // counted as admitted, and its drain is queued as a read's would be,
    // under the condition that orders it with a stop.
    let rejected = unsafe {
        if core.failed() || core.stopping() {
            Some(parked)
        } else {
            let batch = core.state(|s| {
                let reads = &mut s.reads;
                reads.batch += 1;
                reads.open = true;
                reads.batch_jobs = jobs;
                reads.batch_began = Some(reads.intake_clock.unwrap_or_else(Instant::now));
                reads.scheduled += count;
                for input in parked {
                    reads.intake.push_back((reads.batch, input));
                }
                reads.batch
            });
            core.intake_len.fetch_add(count, Ordering::Release);
            submit_drain(core, batch);
            None
        }
    };
    drop(held);
    for input in rejected.into_iter().flatten() {
        // SAFETY: no lane job holds the input; the reply owns it.
        unsafe { reject(core, input, core.error(libc::EIO as u64)) };
    }
}

/// Physical output spans are disjoint; lane offsets retain the protocol's
/// fixed striping. Nothing is assigned to a lane other than its owning stripe.
/// A span that continues its lane's previous one in both lane and output
/// offsets (a single lane crossing a stripe) extends it.
fn parts(offset: u64, length: usize, count: usize) -> [Vec<(u64, usize, usize)>; LANES] {
    let mut result: [Vec<(u64, usize, usize)>; LANES] = std::array::from_fn(|_| Vec::new());
    let mut copied = 0;
    while copied < length {
        let (lane, logical, amount) =
            lanes::read_part(offset + copied as u64, length - copied, count as u32);
        match result[lane].last_mut() {
            Some(last) if last.0 + last.2 as u64 == logical && last.1 + last.2 == copied => {
                last.2 += amount
            }
            _ => result[lane].push((logical, copied, amount)),
        }
        copied += amount;
    }
    result
}

/// How long a drain spins for the next read when reads come at least this
/// close together and the small-reads switch is on: about two of FSKit's
/// per-read turns at its ceiling, so a steady stream never lets it end.
const INTAKE_LINGER: Duration = Duration::from_micros(50);
/// How long a batch takes reads. Every job the core queues at once counts
/// itself first, so no read passes it, and a spinning drain ends for it. A
/// delayed job (a write flush, a folder-change tick) is queued uncounted
/// when its delay ends: the reads that join a batch up to this long after the
/// batch began can still start ahead of it, it waits for their preparation
/// too, and a drain that spins for the next read keeps it waiting up to
/// INTAKE_LINGER more after the last of them starts.
const INTAKE_BATCH: Duration = Duration::from_millis(1);

/// How long a drain that ran out of reads spins for the next one: the
/// linger while the switch is `enabled` and the latest gap between read
/// callbacks, `gap_ns`, was shorter than it, and not at all otherwise, so one
/// read alone never makes the drain spin, whatever the switch says.
fn linger(enabled: bool, gap_ns: u64) -> Duration {
    if enabled && gap_ns < INTAKE_LINGER.as_nanos() as u64 {
        INTAKE_LINGER
    } else {
        Duration::ZERO
    }
}

struct DrainJob {
    core: *const Core,
    /// The batch of the intake this drain starts.
    batch: u64,
    /// Held through the job's return, as for every executor job.
    owner: native::Strong,
}

/// Queues the drain of the intake's `batch` on the serial executor.
unsafe fn submit_drain(core: &Core, batch: u64) {
    let job = Box::into_raw(Box::new(DrainJob {
        core,
        batch,
        // SAFETY: the native owner is live while it calls into its core.
        owner: unsafe { native::Strong::retain(core.native) },
    }));
    // SAFETY: run_drain consumes the job exactly once.
    unsafe { core.executor.submit(job.cast(), run_drain) };
}

unsafe extern "C" fn run_drain(context: *mut c_void) {
    let _pool = native::Pool::push();
    // SAFETY: submit_drain leaked exactly this box for exactly one call.
    let DrainJob { core, batch, owner } = *unsafe { Box::from_raw(context.cast::<DrainJob>()) };
    // SAFETY: the job's owner keeps the core alive; this is the executor.
    unsafe { drain(&*core, batch) };
    // The native owner goes last, after every Rust value the drain dropped.
    drop(owner);
}

enum Step {
    Start(Input),
    Wait,
    End,
}

/// Starts the reads of the intake's `batch` in arrival order on the serial
/// executor, as one executor job per read would. The batch takes reads until
/// the executor is given another job or its drain ends, so it never starts a
/// read ahead of a job queued before the read arrived, and a job queued after
/// it waits only for the reads that arrived before that job.
unsafe fn drain(core: &Core, batch: u64) {
    let now = crate::clock::nanoseconds(libc::CLOCK_MONOTONIC_RAW);
    // SAFETY: only the serial executor reads the switch.
    let enabled = unsafe { (*core.small_reads.get()).get(now as f64 / 1e9) };
    let mut last = Instant::now();
    loop {
        let wait = linger(enabled, core.arrival_gap.load(Ordering::Relaxed));
        let jobs = core.jobs.load(Ordering::Acquire);
        let held = core.lock();
        // SAFETY: condition held; the intake and the batch change together.
        let step = unsafe {
            core.state(|s| {
                let reads = &mut s.reads;
                if reads.intake.front().is_some_and(|(of, _)| *of == batch) {
                    let (_, input) = reads.intake.pop_front().expect("a waiting read");
                    reads.scheduled -= 1;
                    reads.starts += 1;
                    return Step::Start(input);
                }
                // Only the newest batch takes reads, and only until the
                // executor is given another job: then that job is next.
                let open = reads.open && reads.batch == batch && reads.batch_jobs == jobs;
                if open && !s.stopping && last.elapsed() < wait {
                    return Step::Wait;
                }
                if reads.batch == batch {
                    reads.open = false;
                }
                Step::End
            })
        };
        drop(held);
        match step {
            Step::Start(input) => {
                core.intake_len.fetch_sub(1, Ordering::Relaxed);
                // SAFETY: serial preparation; the input passes to the
                // request that answers it.
                unsafe { start(core, input) };
                last = Instant::now();
            }
            Step::Wait => {
                while core.intake_len.load(Ordering::Acquire) == 0
                    && core.jobs.load(Ordering::Acquire) == jobs
                    && last.elapsed() < wait
                {
                    std::hint::spin_loop();
                }
            }
            Step::End => return,
        }
    }
}

/// FSKit splits one pread into 1 MiB callbacks that reach the executor as a
/// burst. Jobs admitted while more reads are scheduled arm their idle lanes,
/// so a lane sends the burst in full groups instead of a lone head first.
/// Every exit of admit reaches the dispatch below; no timer delays a lane.
/// The drain counted the read out of `scheduled` as it took it.
unsafe fn start(core: &Core, input: Input) {
    crate::read_profile::record_queue_wait(crate::read_profile::elapsed_ns(input.submitted));
    // The processor's clock stays up while reads stream (read_warmth.rs).
    crate::read_warmth::touch();
    // SAFETY: serial preparation; the input passes to what answers it.
    unsafe { admit(core, input) };
    // SAFETY: serial executor, no condition or reader monitor held.
    unsafe { dispatch_armed(core, false) };
}

/// Dispatches an armed lane's FIFO head once no scheduled read remains or the
/// lane has waited through one group's worth of starts, and at once before the
/// executor waits on reads or runs other work. A lane holding a full group, or
/// behind another lane's long burst, therefore never idles for long.
pub(super) unsafe fn dispatch_armed(core: &Core, force: bool) {
    let held = core.lock();
    // SAFETY: condition owns the lane queues; busy passes to each dispatched
    // head exactly as a ready job at admission did.
    let ready: [Option<Box<LaneJob>>; LANES] = unsafe {
        core.state(|s| {
            let flush = force || s.reads.scheduled == 0;
            let starts = s.reads.starts;
            std::array::from_fn(|index| {
                let lane = &mut s.reads.lanes[index];
                // Each start adds at most one job per lane, so this also
                // releases a lane as soon as it holds a full group.
                let waited = starts - lane.armed >= (protocol::TLShareReadBatchMaximum - 1) as u64;
                if lane.busy || !(flush || waited) {
                    return None;
                }
                let job = lane.pending.pop_front()?;
                lane.busy = true;
                Some(job)
            })
        })
    };
    drop(held);
    for job in ready.into_iter().flatten() {
        // SAFETY: each unique task moves to an asynchronous retaining executor;
        // run_lane regroups the rest of its FIFO under the condition.
        unsafe { core.submit_read(run_lane, Box::into_raw(LaneWork::single(*job)).cast()) };
    }
}

unsafe fn admit(core: &Core, input: Input) {
    let started = Instant::now();
    // A batch of the read's file that travels beside the executor settles
    // first: a file's reads and its batches take turns, and the reads that
    // arrived behind this one wait with it.
    // SAFETY: serial executor, no condition held.
    unsafe {
        if let Some(file) = input.key {
            core.wait_flight(|key| key == file);
        }
        core.begin_unit();
    }
    // SAFETY: only serial preparation inspects namespace/handle ownership.
    if !unsafe { core.read_ready(input.item.pointer, input.offset, input.wanted) } {
        // SAFETY: serial preparation has no condition or reader monitor held.
        if let Some(key) = input.key {
            // SAFETY: stale size/missing handle preparation conflicts only with
            // this file; an actual buffered write retains its global barrier.
            unsafe { core.wait_file_read(key) };
        }
    }
    let held = core.lock();
    // SAFETY: immutable family lease has an atomic reference count; configuration
    // changes/metadata remain serialized behind active demand completion.
    let (family, failed) = unsafe { core.state(|s| (s.reads.family.clone(), s.reads.failed)) };
    drop(held);
    let failed = failed || family.as_ref().is_some_and(|family| family.failed());
    if failed {
        let held = core.lock();
        // SAFETY: condition closes admission while existing borrowers retire.
        unsafe { core.state(|s| s.reads.failed |= s.reads.active != 0) };
        drop(held);
        crate::read_profile::record_read(crate::read_profile::elapsed_ns(started), 0, true);
        // SAFETY: no lane was admitted; the independent reply owns its input.
        unsafe { park_or_reject(core, input, core.error(libc::EIO as u64), family.as_deref()) };
        return;
    }
    let family = if let Some(family) = family {
        Ok(Some(family))
    } else {
        // SAFETY: no active foreground demand needs the primary monitor here.
        unsafe { read_operations::demand_family(core.reader) }
    };
    let family = match family {
        Ok(Some(family)) => family,
        Ok(None) => {
            // SAFETY: fixed TCP fallback keeps serial behavior; no owner
            // condition or monitor is held while foreground work retires.
            unsafe { core.wait_reads() };
            // SAFETY: the serial backend borrows the job's retained inputs.
            let read = unsafe {
                backend::serial_read(
                    core,
                    input.item.pointer,
                    input.offset,
                    input.wanted,
                    input.buffer.pointer,
                )
            };
            match read {
                Ok((file, amount)) => {
                    // SAFETY: transfer the file to the independent completion job.
                    unsafe { queue_reply(core, input, Some(file), amount, None) };
                }
                Err(error) => {
                    // SAFETY: the failed read leaves its input to the reply.
                    unsafe { reject(core, input, error) };
                }
            }
            return;
        }
        Err(failure) => {
            crate::read_profile::record_read(crate::read_profile::elapsed_ns(started), 0, true);
            let error = Failure::reader(failure, c"read");
            // SAFETY: the independent reply owns its input.
            unsafe { park_or_reject(core, input, error, None) };
            return;
        }
    };
    // SAFETY: serial preparation either passed the barrier or needs no metadata.
    let prepared =
        match unsafe { core.prepare_read(input.item.pointer, input.offset, input.wanted) } {
            Ok(prepared) => prepared,
            Err(error) => {
                crate::read_profile::record_read(crate::read_profile::elapsed_ns(started), 0, true);
                // SAFETY: no lane job was admitted; the reply owns its input.
                unsafe { park_or_reject(core, input, error, Some(&family)) };
                return;
            }
        };
    if prepared.size > i64::MAX as u64 || prepared.amount > isize::MAX as usize {
        let error = core.error(libc::EINVAL as u64);
        crate::read_profile::record_read(crate::read_profile::elapsed_ns(started), 0, true);
        // SAFETY: preserve the existing lane engine's bounds before allocation
        // or pointer arithmetic; preparation and input leases remain local.
        unsafe { reject(core, input, error) };
        return;
    }
    if prepared.amount == 0 {
        crate::read_profile::record_read(crate::read_profile::elapsed_ns(started), 0, false);
        // SAFETY: retained file/input, no transfer borrowed the output.
        unsafe { queue_reply(core, input, Some(prepared.file), 0, None) };
        return;
    }
    let count = family.family.children.len() + 1;
    // SAFETY: primary retained; physical demand history has a short independent
    // mutex, so it never waits for a lane's transport operation monitor.
    let policy = unsafe {
        read_operations::demand_policy(
            core.reader,
            prepared.handle,
            input.offset as u64,
            prepared.amount,
        )
    };
    let fragments = parts(input.offset as u64, prepared.amount, count);
    let remaining = fragments.iter().filter(|p| !p.is_empty()).count();
    // SAFETY: the retained FSKit buffer exposes its writable bytes, which stay
    // valid while the request below retains it.
    let output = unsafe { native::mutable_bytes(input.buffer.pointer) };
    if output.is_null() {
        let error = core.error(libc::EINVAL as u64);
        crate::read_profile::record_read(crate::read_profile::elapsed_ns(started), 0, true);
        // SAFETY: no transfer was dispatched; input and error remain owned.
        unsafe { reject(core, input, error) };
        return;
    }
    let (key, offset, trace) = (input.key, input.offset, input.trace);
    let mut input = input;
    let reply = input.reply.take();
    // Native jobs cross only the audited C executor boundary. Its lifetime and
    // disjoint-output contract is stricter than a general Rust Send interface.
    #[allow(clippy::arc_with_non_send_sync)]
    let request = Arc::new(Request {
        core,
        input,
        prepared,
        family: family.clone(),
        output,
        remaining: AtomicUsize::new(remaining),
        lanes: AtomicUsize::new(remaining),
        answer: Mutex::new(Answer { error: None, reply }),
        policy,
        prefetched: AtomicU64::new(0),
        started,
        rank: AtomicU64::new(0),
    });
    let held = core.lock();
    // SAFETY: condition owns the bounded per-lane queue and admission counters.
    let (admitted, previous_family) = unsafe {
        core.state(|s| {
            if s.reads.failed || request.family.failed() {
                return (false, None);
            }
            s.reads.active += 1;
            let rank = s.reads.rank(key, offset as u64, request.prepared.amount);
            request.rank.store(rank, Ordering::Relaxed);
            if let Some(key) = key {
                *s.reads.active_files.entry(key).or_default() += 1;
            }
            let previous_family = s.reads.family.replace(family);
            let starts = s.reads.starts;
            for (index, parts) in fragments.into_iter().enumerate() {
                if parts.is_empty() {
                    continue;
                }
                let job = Box::new(LaneJob {
                    request: Arc::clone(&request),
                    index,
                    parts,
                });
                let lane = &mut s.reads.lanes[index];
                // SAFETY: immutable family retains lane; the leaf-locked announcement
                // precedes queue publication and uses no worker condition. Its
                // streaming flag comes from the request's immutable policy, which
                // retirement classifies again.
                read_operations::demand_queued(
                    request.family.family.reader(index),
                    request.prepared.handle,
                    crate::cache::streams(request.policy.ahead),
                );
                // A busy lane's owner takes it next; an idle lane is armed.
                if !lane.busy && lane.pending.is_empty() {
                    lane.armed = starts;
                }
                // Behind every job of its own or an older pread.
                let at = lane
                    .pending
                    .iter()
                    .position(|queued| queued.request.rank.load(Ordering::Relaxed) > rank)
                    .unwrap_or(lane.pending.len());
                lane.pending.insert(at, job);
            }
            (true, previous_family)
        })
    };
    drop(held);
    drop(previous_family);
    if !admitted {
        // No lane job holds the request: it hands its input back to the reply.
        let request = Arc::into_inner(request).expect("an unadmitted request has one owner");
        let mut input = request.input;
        input.reply = request
            .answer
            .into_inner()
            .unwrap_or_else(PoisonError::into_inner)
            .reply;
        let error = core.error(libc::EIO as u64);
        crate::read_profile::record_read(crate::read_profile::elapsed_ns(started), 0, true);
        // SAFETY: failed admission dispatched no job; the reply owns its input.
        unsafe { park_or_reject(core, input, error, Some(&request.family)) };
        return;
    }
    if crate::read_report::started(request.prepared.amount) {
        // SAFETY: a stateless effect, with no lock or state borrow held.
        unsafe { (core.io.report)() };
    }
    read_trace::record(read_trace::ADMIT, trace, remaining as u64);
}

/// One contiguous lane span of at most one payload is one batch entry, wherever
/// it lies in its request: a callback crossing a stripe is one entry per lane.
fn batch_eligible(parts: &[(u64, usize, usize)]) -> bool {
    parts.len() == 1 && parts[0].2 <= protocol::TLSharePayloadBytes as usize
}

/// A single eligible job without read-ahead can be requested behind a busy
/// lane's transaction as a one-entry batch. A job with read-ahead keeps the
/// ordinary read, which starts its stream.
fn lone_batch(job: &LaneJob) -> bool {
    batch_eligible(&job.parts) && job.request.policy.ahead == 0
}

/// A lone head that is a whole 1 MiB FSKit callback is the start of a larger
/// pread: it goes as a one-entry batch, so the rest of that read is requested
/// behind it while it is in flight. A smaller lone read stays ordinary.
fn burst_head(job: &LaneJob) -> bool {
    lone_batch(job) && job.parts[0].2 == protocol::TLSharePayloadBytes as usize
}

fn batch_reads(jobs: &[LaneJob], index: usize) -> Vec<read_operations::DemandRead> {
    jobs.iter()
        .map(|job| {
            let request = &job.request;
            let (offset, destination, length) = job.parts[0];
            read_operations::DemandRead {
                entry: crate::protocol::ReadBatchEntry {
                    handle: request.prepared.handle,
                    offset,
                    length: length as u32,
                },
                size: lanes::lane_size(
                    request.prepared.size,
                    (request.family.family.children.len() + 1) as u32,
                    index as u32,
                ),
                // SAFETY: parts() keeps destination + length within the
                // request's prepared amount, which its retained output holds.
                buffer: unsafe { request.output.add(destination) },
                ahead: request.policy.ahead,
            }
        })
        .collect()
}

unsafe extern "C" fn run_lane(context: *mut c_void) {
    // SAFETY: executor consumes one owned task, retaining volume through RETURN.
    let LaneWork { mut jobs, pending } = unsafe { *Box::from_raw(context.cast::<LaneWork>()) };
    // SAFETY: every admitted request retains the native volume and core.
    let core = unsafe { &*jobs[0].request.core };
    let index = jobs[0].index;
    let regroup = pending.is_none() && jobs.len() == 1;
    let held = core.lock();
    // SAFETY: collect only the already-prepared FIFO prefix; no fill delay,
    // skipping an ineligible head, or metadata/barrier crossing is possible.
    let cancelled = unsafe {
        core.state(|s| {
            let cancelled = s.reads.failed || jobs[0].request.family.failed();
            if regroup && batch_eligible(&jobs[0].parts) {
                let lane = &mut s.reads.lanes[index];
                while jobs.len() < protocol::TLShareReadBatchMaximum as usize {
                    let Some(next) = lane.pending.front() else {
                        break;
                    };
                    if !batch_eligible(&next.parts)
                        || !Arc::ptr_eq(&jobs[0].request.family, &next.request.family)
                    {
                        break;
                    }
                    jobs.push(*lane.pending.pop_front().unwrap());
                }
            }
            cancelled
        })
    };
    drop(held);
    crate::read_profile::record_lane_group(jobs.len());
    read_trace::own_lane(index);
    read_trace::record(
        read_trace::LANE,
        jobs[0].request.input.trace,
        jobs.len() as u64 | u64::from(pending.is_some()) << 8,
    );
    let mut consumed = [0; protocol::TLShareReadBatchMaximum as usize];
    let mut successor = None;
    // Jobs whose bytes were delivered in this turn, and when each request
    // they completed was handed its reply.
    let mut delivered = [false; protocol::TLShareReadBatchMaximum as usize];
    let mut replied = Vec::new();
    let mut result = if cancelled {
        if let Some(pending) = &pending {
            // A cancelled primed successor still reports work already posted;
            // its banks remain quarantined until proven-final family cleanup.
            crate::read_profile::record_batch(jobs.len(), true, &pending.phases);
            crate::read_profile::record_dma_wait(pending.phases.receive_ns);
        }
        read_operations::Outcome {
            success: false,
            error: None,
        }
    } else if jobs.len() == 1 && pending.is_none() && !burst_head(&jobs[0]) {
        let job = &jobs[0];
        let request = &job.request;
        let lanes = (request.family.family.children.len() + 1) as u32;
        let (offset, _, length) = job.parts[0];
        let next_page = request
            .policy
            .next_page(offset, length, lanes, index as u32);
        // SAFETY: family retains lane; scheduler grants sole foreground owner
        // and every request retains its disjoint output until completion.
        let (result, count) = unsafe {
            read_operations::demand_lane(
                request.family.family.reader(index),
                request.prepared.handle,
                lanes::lane_size(request.prepared.size, lanes, index as u32),
                request.output,
                &job.parts,
                request.policy.ahead,
                next_page,
            )
        };
        consumed[0] = count;
        result
    } else {
        let reads = batch_reads(&jobs, index);
        // SAFETY: eligibility grants disjoint output spans; family and all
        // inputs stay retained until collective retirement and callback return.
        let (result, counts, next_pending) = unsafe {
            read_operations::demand_batch(
                jobs[0].request.family.family.reader(index),
                &reads,
                pending,
                // The engine asks only once the server accepted this
                // transaction and at most 3 MiB of its payload is left to
                // land (or after its ACK): whatever eligible jobs have arrived
                // by then go as its successor.
                || {
                    // At most one successor leaves the FIFO per transaction.
                    if successor.is_some() {
                        return None;
                    }
                    let held = core.lock();
                    // SAFETY: a short FIFO ownership transfer; no native callback or
                    // I/O occurs with the volume condition held. The current lane
                    // remains busy until this owned successor is dispatched.
                    let collected = core.state(|s| {
                        let lane = &mut s.reads.lanes[index];
                        let mut count = 0;
                        if !s.reads.failed && !jobs[0].request.family.failed() {
                            for next in lane
                                .pending
                                .iter()
                                .take(protocol::TLShareReadBatchMaximum as usize)
                            {
                                if !batch_eligible(&next.parts)
                                    || !Arc::ptr_eq(&jobs[0].request.family, &next.request.family)
                                {
                                    break;
                                }
                                count += 1;
                            }
                        }
                        if count == 0 || count == 1 && !lone_batch(&lane.pending[0]) {
                            return None;
                        }
                        Some(
                            (0..count)
                                .map(|_| *lane.pending.pop_front().unwrap())
                                .collect::<Vec<_>>(),
                        )
                    });
                    drop(held);
                    let collected = collected?;
                    let reads = batch_reads(&collected, index);
                    successor = Some(Box::new(LaneWork {
                        jobs: collected,
                        pending: None,
                    }));
                    Some(reads)
                },
                // A job's bytes are final: its request replies once every
                // fragment is, from a read worker, while this transaction
                // goes on. A failed family's job stays undelivered.
                |job: usize, consumed: u64| {
                    let request = &jobs[job].request;
                    if request.family.failed() {
                        return;
                    }
                    request.prefetched.fetch_add(consumed, Ordering::Relaxed);
                    delivered[job] = true;
                    if request.remaining.fetch_sub(1, Ordering::AcqRel) == 1 {
                        replied.push(Instant::now());
                        // The reply holds the request in `active` until its
                        // result is built. This lane still holds its own
                        // count, so `lanes` cannot reach zero before.
                        request.lanes.fetch_add(1, Ordering::Relaxed);
                        // SAFETY: the request retains every input; its fence
                        // stays held until that reply retires it.
                        queue_verified_reply(core, request);
                    }
                },
            )
        };
        for submitted in replied {
            crate::read_profile::record_verified_reply(crate::read_profile::elapsed_ns(submitted));
        }
        if let Some(next) = &mut successor {
            next.pending = next_pending;
        }
        consumed = counts;
        result
    };
    // An independent family watch can revoke an all-hit cohort or sibling DMA.
    result.success &= !jobs[0].request.family.failed();
    let error = result
        .error
        .map(|failure| Failure::reader(failure, c"read"));
    for ((job, consumed), delivered) in jobs.iter().zip(consumed).zip(delivered) {
        // A delivered job already counted its read-ahead, and its request's
        // reply may already have taken the stored error.
        if delivered {
            continue;
        }
        let request = &job.request;
        request.prefetched.fetch_add(consumed, Ordering::Relaxed);
        if !result.success {
            let mut stored = request.answer.lock().unwrap();
            if stored.error.is_none() {
                stored.error = Some(error.unwrap_or_else(|| core.error(libc::EIO as u64)));
            }
        }
    }
    let held = core.lock();
    // SAFETY: every group output borrow returned before lane ownership advances.
    let (next, can_prefetch) = unsafe {
        core.state(|s| {
            s.reads.failed |= !result.success;
            let lane = &mut s.reads.lanes[index];
            let next = successor
                .take()
                .or_else(|| lane.pending.pop_front().map(|job| LaneWork::single(*job)));
            lane.busy = next.is_some();
            (next, !s.reads.failed)
        })
    };
    drop(held);
    read_trace::record(
        read_trace::DONE,
        jobs[0].request.input.trace,
        u64::from(result.success),
    );
    if let Some(next) = next {
        read_trace::record(
            read_trace::DISPATCH,
            next.jobs[0].request.input.trace,
            next.jobs.len() as u64,
        );
        // SAFETY: independent successor can retire while callbacks reenter metadata.
        unsafe { core.submit_read(run_lane, Box::into_raw(next).cast()) };
    }
    for job in &jobs {
        // SAFETY: one balance per original queued demand; no volume lock held.
        unsafe {
            read_operations::demand_retired(
                job.request.family.family.reader(index),
                job.request.prepared.handle,
                crate::cache::streams(job.request.policy.ahead),
                can_prefetch,
            )
        };
    }
    let mut completions = Vec::with_capacity(jobs.len());
    let mut retiring = Vec::with_capacity(jobs.len());
    for (job, delivered) in jobs.iter().zip(delivered) {
        let request = &job.request;
        // An undelivered fragment ends here, and replies if it was the
        // request's last; a delivered one was counted when delivered.
        let reply = !delivered && request.remaining.fetch_sub(1, Ordering::AcqRel) == 1;
        let mut parked = false;
        if reply {
            // SAFETY: last original-request fragment constructs its snapshot while
            // ALL member fences are still held; no callback may run inside this loop.
            let mut completion = unsafe { finish_request(core, request) };
            // A read that met the failed session waits for the one that
            // resumes the volume while a lost link's hold holds it.
            // SAFETY: the request retains its input; no callback runs here.
            parked = completion.error.is_some() && unsafe { park(core, request, &mut completion) };
            if !parked {
                completions.push(completion);
            }
        }
        // The last lane holding the request retires it from `active`, even
        // when another lane replied: until then that lane still runs. A reply
        // whose result is not yet built holds it too, so a replying lane
        // gives up its count only after building that result.
        let active = request.lanes.fetch_sub(1, Ordering::AcqRel) == 1;
        if reply || active {
            let rank = if reply {
                request.rank.load(Ordering::Relaxed)
            } else {
                0
            };
            retiring.push((&request.input, reply && !parked, active, rank));
        }
    }
    // SAFETY: all results constructed and every member's output borrower ended.
    unsafe { retire(core, &retiring) };
    let invoked = completions.len() as u64;
    for completion in completions {
        // SAFETY: no member fences/owner locks remain; jobs retain all buffers,
        // items, family and replies until the entire callback cohort returns.
        unsafe { answer(core, completion) };
    }
    read_trace::record(read_trace::INVOKED, jobs[0].request.input.trace, invoked);
    read_trace::own_lane(usize::MAX);
}

/// A request whose every fragment was delivered replies on its own read
/// worker: the lane owner never constructs a result or invokes FSKit.
unsafe fn queue_verified_reply(core: &Core, request: &Arc<Request>) {
    let job = Arc::into_raw(Arc::clone(request));
    // SAFETY: the worker consumes the owned reference and retains the volume.
    unsafe { core.submit_read(run_verified_reply, job.cast_mut().cast()) };
}

unsafe extern "C" fn run_verified_reply(context: *mut c_void) {
    // SAFETY: executor consumes the one reference queue_verified_reply made.
    let request = unsafe { Arc::from_raw(context.cast::<Request>()) };
    // SAFETY: every admitted request retains the native volume and core.
    let core = unsafe { &*request.core };
    // SAFETY: the output is complete and the request's range still holds back
    // conflicting writes while its snapshot is constructed.
    let completion = unsafe { finish_request(core, &request) };
    let rank = request.rank.load(Ordering::Relaxed);
    // Once the result exists, the last of this reply and the request's lane
    // ends retires `active`.
    let active = request.lanes.fetch_sub(1, Ordering::AcqRel) == 1;
    // SAFETY: no output borrower remains and the result is constructed.
    unsafe { retire(core, &[(&request.input, true, active, rank)]) };
    // SAFETY: fences retired; no owner lock is held.
    unsafe { answer(core, completion) };
}

impl Core {
    /// Cancel an unclaimed hint before a stop, a handover or a file
    /// retirement. The caller holds the volume condition.
    pub(super) unsafe fn cancel_advice(&self, file: Option<u64>) {
        // SAFETY: the caller serializes all changes to the scan.
        let (action, was_engaged, engaged) = unsafe {
            self.state(|s| {
                let was_engaged = s.reads.scan.engaged();
                if !was_engaged {
                    return (crate::kernel_advice::Action::None, false, false);
                }
                let action = s.reads.scan.reset(file);
                (action, true, s.reads.scan.engaged())
            })
        };
        if engaged != was_engaged {
            self.scan_engaged.store(engaged, Ordering::Release);
        }
        if action == crate::kernel_advice::Action::Withdraw
            && let Some(port) = self.reader().port()
        {
            port.region().publish_advice(None);
        }
    }

    /// Builds a successful read's attribute projection and updates kernel
    /// read-ahead scan tracking under one volume condition lock. Concurrent
    /// reads when no scan is engaged finish with two state checks and never
    /// touch the port mutex, shared-memory `adviceEnable` word, or
    /// `scan_engaged`.
    unsafe fn projection_and_advise(&self, request: &Request, amount: usize) -> Projection {
        let file_ptr = request.prepared.file.pointer;
        let held = self.lock();
        // SAFETY: request retains its file record and the volume condition is held.
        let (projection, record, reference, was_engaged, check_advice) = unsafe {
            self.state(|s| {
                let (projection, record, reference) =
                    self.projection_in_state(s, file_ptr, ptr::null_mut());
                let engaged = s.reads.scan.engaged();
                let serial = s.reads.active == 1 && s.reads.ranges.len() == 1;
                (
                    projection,
                    record,
                    reference,
                    engaged,
                    engaged || (serial && amount == protocol::TLSharePayloadBytes as usize),
                )
            })
        };
        if check_advice {
            // SAFETY: condition held; request retains its file record and range fence.
            unsafe { self.advise_scan_locked(request, amount, record, reference, was_engaged) };
        }
        drop(held);
        projection
    }

    /// Updates kernel read-ahead scan state while the volume condition is held.
    /// No file access, callbacks or waiting for the Agent here.
    unsafe fn advise_scan_locked(
        &self,
        request: &Request,
        amount: usize,
        record: Record,
        reference: FileRef,
        was_engaged: bool,
    ) {
        use crate::kernel_advice::Action;
        let offset = request.input.offset as u64;
        let key = request.input.key;
        let size = request.prepared.size;
        let file_ptr = request.prepared.file.pointer;
        // SAFETY: the request retains its file record and the volume condition is held.
        let unsynchronized = unsafe { self.unsynchronized(file_ptr) };
        // SAFETY: the request retains its file record and the volume condition is held.
        let write_open = unsafe { self.write_open(file_ptr) };
        let record_disqualified = amount != protocol::TLSharePayloadBytes as usize
            || record.writable
            || write_open
            || unsynchronized
            || record.handle != request.prepared.handle
            || record.revocation != crate::volume::RotorFSFileRevocationNone as u64;
        if !was_engaged {
            if key.is_none() || record_disqualified {
                return;
            }
            let Some(port) = self.reader().port() else {
                return;
            };
            if !port.region().advice_enabled() {
                return;
            }
        }
        // SAFETY: the condition orders scan publication against withdrawal.
        let (action, engaged) = unsafe {
            self.state(|s| {
                let action = match key {
                    None => s.reads.scan.reset(None),
                    Some(key) => {
                        if record_disqualified
                            || s.stopping
                            || s.holding
                            || s.invalidated
                            || s.reads.failed
                            || s.writes.has_file(file_ptr)
                            || s.flight == Some(key)
                        {
                            s.reads.scan.reset(None)
                        } else {
                            let serial = s.reads.active == 1 && s.reads.ranges.len() == 1;
                            let now = s.reads.scan_clock.unwrap_or_else(Instant::now);
                            s.reads.scan.observe(
                                (key, request.prepared.handle),
                                offset,
                                size,
                                serial,
                                now,
                            )
                        }
                    }
                };
                (action, s.reads.scan.engaged())
            })
        };
        match action {
            Action::None => {
                if engaged != was_engaged {
                    self.scan_engaged.store(engaged, Ordering::Release);
                }
            }
            Action::Withdraw => {
                if engaged != was_engaged {
                    self.scan_engaged.store(engaged, Ordering::Release);
                }
                if let Some(port) = self.reader().port() {
                    port.region().publish_advice(None);
                }
            }
            Action::Issue => {
                let port = self.reader().port();
                if let Some(port) = port.as_ref().filter(|p| p.region().advice_enabled()) {
                    if engaged != was_engaged {
                        self.scan_engaged.store(engaged, Ordering::Release);
                    }
                    // SAFETY: no borrow of the namespace escapes this lock.
                    let paths = unsafe { (&*self.ns()).paths(reference) };
                    let hint = paths
                        .into_iter()
                        .find(|path| path.len() < 1024)
                        .map(|path| crate::region::Advice {
                            file: reference.identifier,
                            size,
                            offset: offset + amount as u64,
                            issued_ns: monotonic(),
                            path,
                        });
                    port.region().publish_advice(hint.as_ref());
                } else {
                    // Advice was disabled or the port detached during the run;
                    // disengage and withdraw any previously active hint.
                    // SAFETY: condition held.
                    let reset_action = unsafe { self.state(|s| s.reads.scan.reset(None)) };
                    if was_engaged {
                        self.scan_engaged.store(false, Ordering::Release);
                    }
                    if reset_action == Action::Withdraw
                        && let Some(port) = port
                    {
                        port.region().publish_advice(None);
                    }
                }
            }
        }
    }
}

/// Whether the volume's kernel read-ahead scan tracker is currently engaged
/// (tracking a candidate or holding an active hint). Only the volume
/// concurrency tests read it.
///
/// # Safety
/// The caller lends a live volume core.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeScanEngaged(core: *const Core) -> bool {
    // SAFETY: caller lends a live volume core; `scan_engaged` is atomic.
    unsafe { (&*core).scan_engaged.load(Ordering::Acquire) }
}

/// Holds the volume's kernel read-ahead scan clock at this instant, so no gap
/// between read callbacks ever reaches an idle limit. No product code calls
/// it: only the volume concurrency tests pin it.
///
/// # Safety
/// The caller lends a live volume core.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumePinScanClock(core: *const Core) {
    // SAFETY: caller lends a live volume core.
    let core = unsafe { &*core };
    let held = core.lock();
    // SAFETY: condition held.
    unsafe { core.state(|s| s.reads.scan_clock = Some(Instant::now())) };
    drop(held);
}

/// Holds the time the volume's read intake reads for every arrival at this
/// instant, so no batch grows too old for the next read: a batch then ends
/// only for a job queued after it began, or with its drain. No product code
/// calls it: only the volume suite pins it.
///
/// # Safety
/// The caller lends a live volume core.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumePinIntakeClock(core: *const Core) {
    // SAFETY: caller lends a live volume core.
    let core = unsafe { &*core };
    let held = core.lock();
    // SAFETY: condition held.
    unsafe { core.state(|s| s.reads.intake_clock = Some(Instant::now())) };
    drop(held);
}

unsafe fn finish_request(core: &Core, request: &Request) -> Completion {
    let (error, reply) = {
        let mut answer = request.answer.lock().unwrap();
        (answer.error.take(), answer.reply.take())
    };
    read_trace::record(
        read_trace::REPLY,
        request.input.trace,
        u64::from(error.is_none()),
    );
    let amount = if error.is_none() {
        request.prepared.amount
    } else {
        0
    };
    if error.is_none() {
        // SAFETY: final fragment owns per-request policy credit and telemetry.
        unsafe {
            read_operations::demand_credit(
                core.reader,
                request.prepared.handle,
                request.policy,
                request.prefetched.load(Ordering::Relaxed),
            );
            read_operations::demand_finished(core.reader, amount);
        }
    }
    // Exactly once per admitted request.
    crate::read_report::finished(amount);
    crate::read_profile::record_read(
        crate::read_profile::elapsed_ns(request.started),
        amount,
        error.is_some(),
    );
    let result = if error.is_none() {
        // SAFETY: retained inputs and the read's range cover the native
        // attribute snapshot and scan-advice tracking under one lock.
        unsafe {
            let projection = core.projection_and_advise(request, amount);
            (core.io.read_result)(&projection, amount)
        }
    } else {
        if core.scan_engaged.load(Ordering::Acquire) {
            let held = core.lock();
            // SAFETY: condition held; cancel any engaged scan on read error.
            unsafe { core.cancel_advice(None) };
            drop(held);
        }
        ptr::null_mut()
    };
    Completion {
        reply,
        result,
        error,
    }
}

/// Admits a read of `length` bytes at `offset` of `item` into `buffer`, which
/// holds `capacity`, and answers it through `reply`, which this call moves
/// out of the caller's storage: the caller never uses it again. Each FSKit
/// input is retained before returning, and the read's range holds back the
/// writes that conflict with it (read_conflict) until it is answered. The
/// intake owns the inputs until the request that answers them does.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSVolumeReadAsync(
    core: *const Core,
    item: *mut c_void,
    offset: i64,
    length: usize,
    buffer: *mut c_void,
    capacity: usize,
    reply: *mut Reply,
) {
    let submitted = Instant::now();
    // SAFETY: the caller moves its reply here; from now on Rust owns it.
    let reply = unsafe { reply.read() };
    // SAFETY: native caller retains volume/core through synchronous admission.
    let core = unsafe { &*core };
    let mut held = core.lock();
    // SAFETY: condition held; only the previous arrival time leaves the state.
    if let Some(last) = unsafe { core.state(|s| s.reads.arrival.replace(submitted)) } {
        let gap = submitted.saturating_duration_since(last);
        core.arrival_gap.store(
            gap.as_nanos().min(u64::MAX as u128) as u64,
            Ordering::Relaxed,
        );
        crate::read_profile::record_arrival_gap(gap);
    }
    // SAFETY: condition held.
    unsafe { core.hold_for_lane_loss(None) };
    let deadline = core.deadline();
    // SAFETY: condition held for each observation, no state borrow across wait.
    while unsafe {
        core.state(|s| {
            !s.stopping
                && (s.operations >= crate::volume::RotorFSVolumeOperationLimit as u64 || s.holding)
        })
    } {
        let (again, signalled) = core.wait(held, deadline);
        held = again;
        if !signalled {
            break;
        }
    }
    // SAFETY: condition protects stopping and operation-capacity state.
    let error = unsafe {
        core.state(|s| {
            if s.stopping {
                libc::ENXIO as u64
            } else if s.operations >= crate::volume::RotorFSVolumeOperationLimit as u64 || s.holding
            {
                libc::EAGAIN as u64
            } else {
                0
            }
        })
    };
    if error != 0 {
        drop(held);
        let completion = Completion {
            reply: Some(reply),
            result: ptr::null_mut(),
            error: Some(core.error(error)),
        };
        // SAFETY: no lock held during reentry.
        unsafe { answer(core, completion) };
        return;
    }
    // SAFETY: condition protects membership; caller still lends the FSKit item.
    let file = unsafe { core.file_for_item(item) };
    let key = (!file.object.is_null()).then_some(file.identifier);
    let input = Input {
        // SAFETY: caller lends each native object through admission; acquire +1.
        item: unsafe { core.keep(item) },
        // SAFETY: mutable buffer remains owned independently through completion.
        buffer: unsafe { core.keep(buffer) },
        reply: Some(reply),
        key,
        offset,
        wanted: length.min(capacity),
        submitted,
        trace: read_trace::next_read(),
    };
    read_trace::record(read_trace::SUBMIT, input.trace, input.wanted as u64);
    // SAFETY: condition orders fences/scheduling with stop; executor retains core.
    unsafe {
        // A job queued before this read, or the batch's age, closes the
        // batch: the read begins the next one, whose drain queues behind
        // whatever was queued meanwhile.
        let jobs = core.jobs.load(Ordering::Acquire);
        let begun = core.state(|s| {
            s.operations += 1;
            s.reads.scheduled += 1;
            if let Some(key) = key {
                s.reads.ranges.push(input.range(key));
            }
            let reads = &mut s.reads;
            let arrived = reads.intake_clock.unwrap_or(submitted);
            let begin = !(reads.open
                && reads.batch_jobs == jobs
                && reads
                    .batch_began
                    .is_some_and(|began| arrived.saturating_duration_since(began) < INTAKE_BATCH));
            if begin {
                reads.batch += 1;
                reads.open = true;
                reads.batch_jobs = jobs;
                reads.batch_began = Some(arrived);
            }
            reads.intake.push_back((reads.batch, input));
            begin.then_some(reads.batch)
        });
        core.intake_len.fetch_add(1, Ordering::Release);
        if let Some(batch) = begun {
            submit_drain(core, batch);
        }
    }
    drop(held);
}

#[cfg(test)]
mod tests {
    use super::*;
    const MIB: usize = 1024 * 1024;
    const STRIPE: u64 = protocol::TLShareReadStripeBytes as u64;

    /// Every span maps back to its physical bytes; together they tile the output.
    fn check(offset: u64, length: usize, count: usize) -> [Vec<(u64, usize, usize)>; LANES] {
        let lanes = parts(offset, length, count);
        let mut covered = vec![false; length];
        for (lane, spans) in lanes.iter().enumerate() {
            for &(logical, destination, amount) in spans {
                for at in (0..amount as u64).step_by(4096).chain([amount as u64 - 1]) {
                    let logical = logical + at;
                    let physical =
                        (logical / STRIPE * count as u64 + lane as u64) * STRIPE + logical % STRIPE;
                    assert_eq!(physical, offset + destination as u64 + at);
                }
                assert!(
                    covered[destination..destination + amount]
                        .iter()
                        .all(|c| !c)
                );
                covered[destination..destination + amount].fill(true);
            }
        }
        assert!(covered.iter().all(|c| *c));
        lanes
    }

    #[test]
    fn a_drain_spins_only_for_a_stream_of_reads_with_the_switch_on() {
        let short = INTAKE_LINGER.as_nanos() as u64 - 1;
        assert_eq!(linger(true, short), INTAKE_LINGER);
        // Off, a drain ends as soon as it runs out of reads.
        assert_eq!(linger(false, short), Duration::ZERO);
        assert_eq!(linger(false, 0), Duration::ZERO);
        // On, a gap of the linger or more, or no second read yet, is no
        // stream.
        assert_eq!(
            linger(true, INTAKE_LINGER.as_nanos() as u64),
            Duration::ZERO
        );
        assert_eq!(linger(true, u64::MAX), Duration::ZERO);
    }

    #[test]
    fn contiguous_unfinished_callbacks_of_one_file_share_a_pread_rank() {
        let mut s = State::default();
        let a = s.rank(Some(1), 0, MIB);
        assert_eq!(s.rank(Some(1), MIB as u64, MIB), a);
        // Another file, and a gap in the same file, are other preads.
        let b = s.rank(Some(2), MIB as u64, MIB);
        let c = s.rank(Some(1), 4 * MIB as u64, MIB);
        assert!(a < b && b < c);
        // Once every callback of a pread finishes, its successor read is new.
        s.finish(a);
        assert_eq!(s.rank(Some(1), 2 * MIB as u64, MIB), a);
        s.finish(a);
        s.finish(a);
        let d = s.rank(Some(1), 3 * MIB as u64, MIB);
        assert!(d > c);
        assert_eq!(s.preads.len(), 3);
        // An unfinished stream takes a new rank every PREAD_SPAN.
        let mut at = 64 * MIB as u64;
        let e = s.rank(Some(3), at, MIB);
        for _ in 1..64 {
            at += MIB as u64;
            assert_eq!(s.rank(Some(3), at, MIB), e);
        }
        assert!(s.rank(Some(3), at + MIB as u64, MIB) > e);
    }

    #[test]
    fn sixteen_mib_reads_split_evenly_across_two_lanes() {
        assert_eq!(STRIPE, 4 * MIB as u64);
        for offset in [
            0,
            16384,
            3 * MIB as u64 + 49152,
            1000 * MIB as u64 + 7 * 16384,
        ] {
            let lanes = check(offset, 16 * MIB, 2);
            for spans in &lanes[..2] {
                assert_eq!(
                    spans.iter().map(|s| s.2).sum::<usize>(),
                    8 * MIB,
                    "{offset}"
                );
            }
            assert!(lanes[2..].iter().all(Vec::is_empty));
        }
    }

    #[test]
    fn unaligned_callbacks_crossing_a_stripe_stay_batch_entries() {
        // One 16 MiB pread at a 16 KiB offset, as FSKit's 1 MiB callbacks.
        let mut jobs = [0; 2];
        for callback in 0..16 {
            let offset = 16384 + (callback * MIB) as u64;
            let lanes = check(offset, MIB, 2);
            let crossing = (offset + MIB as u64 - 1) / STRIPE != offset / STRIPE;
            assert_eq!(
                lanes.iter().filter(|s| !s.is_empty()).count(),
                1 + crossing as usize
            );
            for (lane, spans) in lanes.iter().enumerate().take(2) {
                if !spans.is_empty() {
                    assert!(batch_eligible(spans), "callback {callback} lane {lane}");
                    jobs[lane] += 1;
                }
            }
        }
        // Each lane's ten spans fit one ReadBatch of at most twelve entries.
        assert_eq!(jobs, [10, 10]);
        assert!(!batch_eligible(&[(0, 0, MIB + 1)]));
        assert!(!batch_eligible(&[(0, 0, 4096), (STRIPE, 4096, 4096)]));
    }

    #[test]
    fn a_single_lane_keeps_a_crossing_callback_whole() {
        let lanes = check(STRIPE - 16384, MIB, 1);
        assert_eq!(lanes[0], [(STRIPE - 16384, 0, MIB)]);
        assert!(batch_eligible(&lanes[0]));
        let lanes = check(STRIPE - 16384, 3 * STRIPE as usize, 1);
        assert_eq!(lanes[0], [(STRIPE - 16384, 0, 3 * STRIPE as usize)]);
    }
}
