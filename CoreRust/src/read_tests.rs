//! The lane loop over made-up effects: preads of descriptors no file has,
//! which a hook (file_hooks) answers, SENDs on a made-up queue pair
//! (ibv::fake) whose send CQ completes each a set number of polls after its
//! post, and an uplink whose frames a scripted client sends. The fixture
//! retains the actual submitted slot bytes and fails the test if a posted
//! slot changes before its completion, if a group's message is posted while
//! a SEND of another group is outstanding, or if a frame leaves out of the
//! order the client posted its receives in.
use super::*;
use crate::big_endian::u64_at;
use crate::protocol;
use crate::{
    crc::checksum as crc,
    file_hooks::{self, Call},
    ibv::{
        self,
        fake::{self, Device},
    },
};
use errno::{Errno, set_errno};
use std::{
    collections::VecDeque,
    ptr,
    sync::{
        Condvar, LazyLock, Mutex, MutexGuard, OnceLock, PoisonError,
        atomic::{AtomicPtr, Ordering},
    },
    thread::{self, ThreadId},
    time::Duration,
};
const P: usize = TLSharePayloadBytes as usize;
const S: usize = protocol::TLShareSlotBytes as usize;
const D: usize = TLShareDepth as usize;
const H: usize = size_of::<protocol::TLShareDataHeader>();
const W: u64 = TLShareWindowMessages as u64;
/// Ten times the most polls any test makes, and far longer than any test
/// waits without a pread, post or completion: a lane loop that stops making
/// progress fails the test instead of hanging the suite.
const STUCK_POLLS: u32 = 100_000;
const STUCK: Duration = Duration::from_secs(10);
/// The first of the descriptors the fixture reads: no file has one, so its
/// pread hook claims every call that names one.
const FD: c_int = 0x4000_0000;
/// The device a fixture's batches are advised on: no file's st_dev, which is
/// 32 bits wide, so its count is apart from every real device's.
const DEVICE: u64 = 1 << 32;
/// The made-up memory region's key.
const KEY: u32 = 0x0bad_cafe;
/// The fixture the engine's callbacks act on. Helpers call pread from
/// libdispatch workers, so it is found through a global rather than a thread
/// local: one fixture is active at a time across test threads (ACTIVATION),
/// and callback bodies take turns (CALLBACK). A pread that waits for others
/// to have been read waits for TURNED, outside its turn.
static ACTIVE: AtomicPtr<Fixture> = AtomicPtr::new(ptr::null_mut());
static ACTIVATION: Mutex<()> = Mutex::new(());
static CALLBACK: Mutex<()> = Mutex::new(());
static TURNED: Condvar = Condvar::new();
/// A posted SEND not yet completed: its slot, the slot's checksum, its
/// request and message, and the polls made before it was posted.
struct Outstanding {
    slot: usize,
    sum: u32,
    id: u64,
    sequence: u64,
    posted: u32,
}
/// One transaction of the scripted client: the fixture's READ (no entries)
/// or a BATCH, and how the client answers its passes.
#[derive(Default)]
struct Txn {
    /// The request IDs it went under: the last is current; a retry of the
    /// pass it followed dropped the earlier ones.
    ids: Vec<u64>,
    entries: Vec<BatchEntry>,
    /// The `next` of each pass's EBADMSG ACK, in order; then success.
    retries: VecDeque<u64>,
    /// Its checks refuse it with this errno (0: admitted).
    refusal: c_int,
    /// A successor's BATCH goes once this many frames of the current pass
    /// of the transaction before it were posted; u64::MAX: once every SEND
    /// of that pass completed.
    lead: u64,
    /// The pass being posted under the current ID: next message and end.
    next: u64,
    end: u64,
    acks: u32,
    /// Its BATCH went during the current pass of the transaction before it.
    sent: bool,
    /// The success ACK of the transaction before it was sent.
    promoted: bool,
}
impl Txn {
    fn id(&self) -> u64 {
        *self.ids.last().unwrap()
    }
    fn messages(&self, length: u64) -> u64 {
        if self.entries.is_empty() {
            length.div_ceil(P as u64)
        } else {
            self.entries.len() as u64
        }
    }
}
/// A finished transaction as Control::finished reported it.
struct Record {
    id: u64,
    error: c_int,
    stage: &'static str,
    phases: ServerReadPhases,
}
struct Fixture {
    device: Box<Device>,
    /// The lane's stop flag, set from `cancel` as the lane starts.
    stop: AtomicI32,
    /// A SEND was posted since the last poll: the next continues its post.
    posting: bool,
    slab: Vec<u8>,
    scratch: Vec<u8>,
    length: u64,
    offset: u64,
    lanes: u32,
    lane: u32,
    reads: u32,
    fail_read: u32,
    read_error: c_int,
    short: usize,
    interrupt: bool,
    cancel: bool,
    outstanding: Vec<Outstanding>,
    /// Every post_send call: (request, first message, count).
    posts: Vec<(u64, u64, u32)>,
    polls: u32,
    /// A SEND completes at the first poll more than this many polls after
    /// its post.
    lag: u32,
    /// The client's transactions: the first is the fixture's READ or batch
    /// (request 99), the others its successors in turn.
    txs: Vec<Txn>,
    /// The transaction whose ACK the client owes next, and how many frames
    /// of its current pass were posted.
    cur: usize,
    pass_posted: u64,
    /// An ordinary read's first ACK asks again from this message (0: never).
    retry: u64,
    wrong_sequence: bool,
    wrong_identity: bool,
    /// A frame the client sends once this many frames were posted.
    stray: Option<(usize, Uplink)>,
    /// The client sends a pass's ACK only once every SEND it posted, a
    /// successor's first group's included, completed.
    late_ack: bool,
    /// Uplink frames sent, polls of U made with no SEND outstanding, and
    /// the SENDs outstanding when each ACK went.
    uplinks: Vec<Uplink>,
    ack_polls: u32,
    ack_outstanding: Vec<usize>,
    /// What admitted() answers at promotion.
    admission: bool,
    /// How long before serve() the idle lane took the first transaction.
    preflight: Duration,
    records: Vec<Record>,
    /// What live() returns, and how far each clock() call moves the clock.
    closed: c_int,
    now: f64,
    tick: f64,
    lives: u32,
    batch_retry: Option<u64>,
    batch_retries: u32,
    phase_delay: bool,
    phase_failure: u8,
    /// Helper threads besides the lane thread (serve()'s `helpers`).
    helpers: u32,
    /// The thread that runs the lane loop, and the preads made on others.
    lane_thread: Option<ThreadId>,
    helper_reads: u32,
    /// Preads begun and not yet returned.
    in_flight: u32,
    /// Every posted message: (request, sequence, slot, checksum of header
    /// and payload).
    frames: Vec<(u64, u64, usize, u32)>,
    /// Messages of the first transaction, by identity (Fixture::message),
    /// whose preads fail, return after a delay in milliseconds, or start
    /// only once the messages before them in `order` were read.
    fail_message: Option<u64>,
    delays: Vec<(u64, u64)>,
    order: Vec<u64>,
    /// The device its batches are advised on.
    advice_device: u64,
    /// The first pread waits until the device holds this many advised
    /// entries.
    await_advice: u32,
    /// Identified messages, in the order their preads returned.
    finished: Vec<u64>,
    /// When a pread, post or completion last happened.
    progressed: Instant,
    activation: Option<MutexGuard<'static, ()>>,
}
fn active<R>(call: impl FnOnce(&mut Fixture) -> R) -> R {
    let _turn = CALLBACK.lock().unwrap_or_else(PoisonError::into_inner);
    let fixture = ACTIVE.load(Ordering::Acquire);
    assert!(!fixture.is_null());
    // SAFETY: the activation keeps this fixture alive and alone; callback
    // bodies run one at a time and neither reenter nor retain references.
    call(unsafe { &mut *fixture })
}
/// Waits, outside any turn, until `ready` holds; each pread's return wakes it.
fn wait_until(ready: impl Fn(&Fixture) -> bool) {
    let mut turn = CALLBACK.lock().unwrap_or_else(PoisonError::into_inner);
    let deadline = Instant::now() + STUCK;
    loop {
        let fixture = ACTIVE.load(Ordering::Acquire);
        assert!(!fixture.is_null());
        // SAFETY: as in active(); this thread holds the turn.
        if ready(unsafe { &*fixture }) {
            return;
        }
        let left = deadline
            .checked_duration_since(Instant::now())
            .expect("a pread waited for others that were never read");
        turn = TURNED
            .wait_timeout(turn, left)
            .unwrap_or_else(PoisonError::into_inner)
            .0;
    }
}
fn pattern(i: u64) -> u8 {
    (i * 37 + i / 251) as u8
}
/// pattern() repeats every 251 * 256 bytes, so any range up to a scratch
/// buffer is one slice of a run computed once: preads copy it and checks
/// compare with it.
fn patterned(position: u64, length: usize) -> &'static [u8] {
    const PERIOD: u64 = 251 * 256;
    static RUN: LazyLock<Vec<u8>> =
        LazyLock::new(|| (0..PERIOD + (P * D) as u64).map(pattern).collect());
    let at = (position % PERIOD) as usize;
    &RUN[at..at + length]
}
impl Fixture {
    fn new(messages: u64) -> Self {
        Self {
            device: Device::new(post_send, no_receive, poll_send, KEY),
            stop: AtomicI32::new(0),
            posting: false,
            slab: vec![0xa5; S * D * 2],
            scratch: vec![0; P * D],
            length: messages * P as u64 - 137,
            offset: 17,
            lanes: 0,
            lane: 0,
            reads: 0,
            fail_read: 0,
            read_error: libc::EIO,
            short: 0,
            interrupt: false,
            cancel: false,
            outstanding: Vec::new(),
            posts: Vec::new(),
            polls: 0,
            lag: 0,
            txs: vec![Txn {
                ids: vec![99],
                end: messages.min(W),
                sent: true,
                promoted: true,
                ..Txn::default()
            }],
            cur: 0,
            pass_posted: 0,
            retry: 0,
            wrong_sequence: false,
            wrong_identity: false,
            stray: None,
            late_ack: false,
            uplinks: Vec::new(),
            ack_polls: 0,
            ack_outstanding: Vec::new(),
            admission: true,
            preflight: Duration::ZERO,
            records: Vec::new(),
            closed: 0,
            now: 100.,
            tick: 0.,
            lives: 0,
            batch_retry: None,
            batch_retries: 0,
            phase_delay: false,
            phase_failure: 0,
            helpers: 0,
            lane_thread: None,
            helper_reads: 0,
            in_flight: 0,
            frames: Vec::new(),
            fail_message: None,
            delays: Vec::new(),
            order: Vec::new(),
            advice_device: DEVICE,
            await_advice: 0,
            finished: Vec::new(),
            progressed: Instant::now(),
            activation: None,
        }
    }
    /// The first transaction's batch entries (empty for a READ).
    fn batch(&mut self) -> &mut Vec<BatchEntry> {
        &mut self.txs[0].entries
    }
    /// Adds a successor of `count` entries whose BATCH goes once `lead`
    /// frames of the pass before it were posted.
    fn successor(&mut self, count: usize, lead: u64) -> &mut Txn {
        let index = self.txs.len();
        let base = 1000 * index as u64;
        let entries = (0..count)
            .map(|i| BatchEntry {
                descriptor: FD + 50 + index as c_int,
                offset: base * 4096 + i as u64 * 8191,
                length: [P as u32, 4096, 17][i % 3],
            })
            .collect();
        self.txs.push(Txn {
            ids: vec![99 + index as u64],
            entries,
            lead,
            ..Txn::default()
        });
        self.txs.last_mut().unwrap()
    }
    /// The first transaction's acknowledgements.
    fn acks(&self) -> u32 {
        self.txs[0].acks
    }
    /// The first transaction's next message to post.
    fn next(&self) -> u64 {
        self.txs[0].next
    }
    /// The message a pread at `offset` starts, for unstriped reads of the
    /// first transaction.
    fn message(&self, descriptor: c_int, offset: u64) -> Option<u64> {
        if self.lanes > 1 {
            None
        } else if self.txs[0].entries.is_empty() {
            let relative = offset.checked_sub(self.offset)?;
            (relative % P as u64 == 0).then_some(relative / P as u64)
        } else {
            let index = self.txs[0]
                .entries
                .iter()
                .position(|entry| entry.descriptor == descriptor && entry.offset == offset)?;
            Some(index as u64)
        }
    }
    fn context(&mut self) -> ReadContext {
        if self.activation.is_none() {
            self.activation = Some(ACTIVATION.lock().unwrap_or_else(PoisonError::into_inner));
        }
        assert!(ACTIVE.load(Ordering::Acquire).is_null());
        self.lane_thread = Some(thread::current().id());
        self.progressed = Instant::now();
        claim_preads();
        self.stop.store(i32::from(self.cancel), Ordering::SeqCst);
        ACTIVE.store(ptr::from_mut(self), Ordering::Release);
        let (slab, bytes) = (self.slab.as_mut_ptr(), self.slab.len());
        ReadContext {
            queue: self.device.queue(slab, bytes, bytes, S as u32),
            stop: Stop {
                own: &self.stop,
                process: ptr::null(),
            },
            slab,
            slab_bytes: bytes,
            staging: self.scratch.as_mut_ptr(),
            staging_bytes: self.scratch.len(),
            message_bytes: S as u32,
            depth: D as u32,
            lanes: self.lanes,
            lane: self.lane,
        }
    }
    fn deactivate(&mut self) {
        if self.activation.is_some() {
            ACTIVE.store(ptr::null_mut(), Ordering::Release);
            self.activation = None;
        }
    }
    fn ownership(&self) {
        for sent in &self.outstanding {
            assert_eq!(
                crc(&self.slab[sent.slot * S..(sent.slot + 1) * S]),
                sent.sum
            );
        }
    }
    /// The transaction a request ID names, and whether it is its current one.
    fn owner(&self, id: u64) -> (usize, bool) {
        let index = self
            .txs
            .iter()
            .position(|t| t.ids.contains(&id))
            .expect("a frame of a known request");
        (index, self.txs[index].id() == id)
    }
    /// Checks the frame in `slot`: data or a refusal of `id`'s message
    /// `sequence`, its payload where it comes from in the lane's file.
    fn verify(&self, slot: usize, id: u64, sequence: u64) {
        let b = &self.slab[slot * S..(slot + 1) * S];
        let t = &self.txs[self.owner(id).0];
        let (logical, n, seed) = if t.entries.is_empty() {
            (
                self.offset + sequence * P as u64,
                (self.length - sequence * P as u64).min(P as u64) as usize,
                0,
            )
        } else {
            let entry = t.entries[sequence as usize];
            (
                entry.offset,
                entry.length as usize,
                entry.descriptor as u64 * 101,
            )
        };
        if t.refusal != 0 {
            assert_eq!(
                crate::protocol::refusal(b, id, sequence, logical, n as u32, crc),
                Some(t.refusal),
                "a refusal frame"
            );
            return;
        }
        let h = DataHeader::decode(b).unwrap();
        assert!(h.matches(id, sequence, logical, n));
        let payload = &b[H..H + n];
        assert!(h.intact(payload));
        // A stripe's bytes are contiguous in the lane's file.
        let mut checked = 0;
        while checked < n {
            let position = logical + checked as u64;
            let (physical, run) = if self.lanes > 1 {
                (
                    (position / TLShareReadStripeBytes as u64 * self.lanes as u64
                        + self.lane as u64)
                        * TLShareReadStripeBytes as u64
                        + position % TLShareReadStripeBytes as u64,
                    (TLShareReadStripeBytes as u64 - position % TLShareReadStripeBytes as u64)
                        as usize,
                )
            } else {
                (position, n)
            };
            let run = run.min(n - checked);
            assert!(payload[checked..checked + run] == *patterned(physical + seed, run));
            checked += run;
        }
    }
    /// Serves the first transaction and its successors to the end; returns
    /// the error and stage of the failure that ended the lane, if one did.
    fn run(&mut self) -> (c_int, &'static str) {
        let (result, _) = self.measured();
        let failure = self
            .records
            .iter()
            .find(|r| r.error != 0)
            .map_or((0, ""), |r| (r.error, r.stage));
        match result {
            Ok(()) => assert_eq!(failure, (0, "")),
            Err(error) if failure.0 != 0 => assert_eq!(error, failure.0),
            Err(error) => return (error, ""),
        }
        failure
    }
    /// As run(), with serve()'s result and the first transaction's phases.
    fn measured(&mut self) -> (Result<(), c_int>, ServerReadPhases) {
        let first = &self.txs[0];
        let tx = Tx {
            id: first.id(),
            descriptor: FD + 42,
            offset: self.offset,
            length: if first.entries.is_empty() {
                self.length
            } else {
                0
            },
            entries: first.entries.clone(),
            device: Some(self.advice_device),
            _fds: Vec::new(),
        };
        let taken = Instant::now() - self.preflight;
        let c = self.context();
        // SAFETY: the fixture owns both banks, disjoint scratch and the
        // callbacks, which the engine calls only during this call.
        let result = unsafe { serve(&c, tx, taken, self.helpers, &mut Script) };
        // No pread outlives the transfer.
        assert_eq!(active(|f| f.in_flight), 0, "a pread outlived the transfer");
        self.deactivate();
        let phases = self
            .records
            .iter()
            .find(|r| r.id == 99)
            .map(|r| r.phases.clone())
            .unwrap_or_default();
        (result, phases)
    }
    fn delay_phase(&self) {
        if self.phase_delay {
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
    }
    /// The EBADMSG ACK due for transaction `index`'s current pass, if any.
    fn retry_due(&self, index: usize) -> Option<u64> {
        let t = &self.txs[index];
        if index > 0 {
            t.retries.front().copied()
        } else if t.entries.is_empty() {
            (self.retry != 0 && t.acks == 0).then_some(self.retry)
        } else {
            self.batch_retry.filter(|_| t.acks < self.batch_retries)
        }
    }
    /// The client's next uplink frame, if it has one to send now: a stray
    /// frame, a successor's BATCH, or the current pass's ACK, which goes
    /// once the pass's frames were posted (their SENDs may be outstanding).
    fn uplink(&mut self) -> Option<Uplink> {
        if let Some((after, frame)) = self.stray
            && self.posts.len() >= after
        {
            self.stray = None;
            return Some(frame);
        }
        let cur = self.cur;
        let t = &self.txs[cur];
        let (messages, end, id) = (t.messages(self.length), t.end, t.id());
        let passed = t.next == end;
        let quiet = !self.outstanding.iter().any(|o| o.id == id);
        let posted = self.pass_posted;
        if !t.entries.is_empty()
            && let Some(s) = self.txs.get_mut(cur + 1)
            && !s.sent
        {
            let due = if s.lead == u64::MAX {
                passed && quiet
            } else {
                posted >= s.lead || passed
            };
            if !due {
                return None;
            }
            s.sent = true;
            s.next = 0;
            s.end = (s.entries.len() as u64).min(W);
            let mut frame = Uplink {
                kind: TLShareUplinkBatch,
                ack_request: id,
                request: s.id(),
                count: s.entries.len(),
                ..Uplink::default()
            };
            for (wire, entry) in frame.entries.iter_mut().zip(&s.entries) {
                *wire = crate::protocol::ReadBatchEntry {
                    handle: entry.descriptor as u64,
                    offset: entry.offset,
                    length: entry.length,
                };
            }
            return Some(frame);
        }
        if !passed {
            return None;
        }
        let retry = self.retry_due(cur);
        let first_posted = self
            .txs
            .get(cur + 1)
            .is_none_or(|s| !s.sent || s.next >= s.end.min(D as u64));
        if self.late_ack && (!self.outstanding.is_empty() || !first_posted) {
            return None;
        }
        // The client absorbs a successor's first group before it answers a
        // failed pass: those frames come first.
        if retry.is_some()
            && let Some(s) = self.txs.get(cur + 1)
            && s.sent
            && s.next < s.end.min(D as u64)
        {
            return None;
        }
        let first = cur == 0;
        let t = &mut self.txs[cur];
        if retry.is_some() && !first {
            t.retries.pop_front();
        }
        let next = retry.unwrap_or(end);
        t.acks += 1;
        let frame = Uplink {
            kind: TLShareUplinkReadAck,
            ack_request: if self.wrong_identity && first { 98 } else { id },
            ack_next: if self.wrong_sequence && first {
                next - 1
            } else {
                next
            },
            ack_status: if retry.is_some() {
                libc::EBADMSG as u32
            } else {
                0
            },
            ..Uplink::default()
        };
        if next < messages {
            t.next = next;
            t.end = messages.min(next + W);
        }
        self.pass_posted = 0;
        self.ack_outstanding.push(self.outstanding.len());
        if let Some(s) = self.txs.get_mut(cur + 1)
            && s.sent
            && s.refusal == 0
        {
            if retry.is_some() {
                // A successor sent in the failed pass is dropped; the client
                // resends it under a new request ID in the retry pass.
                let id = s.id() + 100;
                s.ids.push(id);
                s.sent = false;
            } else if next == messages {
                s.promoted = true;
                self.cur += 1;
            }
        }
        Some(frame)
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        self.deactivate();
    }
}
/// Installs, once for the binary, the hook that answers the fixture's
/// preads: those of its made-up descriptors.
fn claim_preads() {
    static HOOK: OnceLock<file_hooks::Installed> = OnceLock::new();
    HOOK.get_or_init(|| {
        file_hooks::install(|call| match *call {
            Call::Read {
                fd,
                bytes,
                count,
                offset,
            } if fd >= FD => Some(file_read(fd, bytes, count, offset)),
            _ => None,
        })
    });
}
/// A pread of the active fixture's lane-local file.
fn file_read(fd: c_int, b: *mut u8, n: usize, offset: u64) -> isize {
    // Waits and delays happen outside the callback turn, so the lane thread
    // and the other helpers go on meanwhile.
    let (message, before, delay) = active(|f| {
        f.in_flight += 1;
        let message = f.message(fd, offset);
        let before = message
            .and_then(|message| f.order.iter().position(|&m| m == message))
            .map(|position| f.order[..position].to_vec());
        let delay = f
            .delays
            .iter()
            .find(|&&(m, _)| Some(m) == message)
            .map(|&(_, ms)| Duration::from_millis(ms));
        (message, before, delay)
    });
    if let Some(before) = before {
        wait_until(|f| before.iter().all(|m| f.finished.contains(m)));
    }
    if let Some(delay) = delay {
        thread::sleep(delay);
    }
    let (device, advised) = active(|f| (f.advice_device, std::mem::take(&mut f.await_advice)));
    if advised != 0 {
        // Advice comes from a worker no pread wakes: a short poll.
        let deadline = Instant::now() + STUCK;
        while read_advice::device(device).held() < advised {
            assert!(Instant::now() < deadline, "the entries were never advised");
            thread::sleep(Duration::from_millis(1));
        }
    }
    let read = active(|f| {
        f.delay_phase();
        let seed = if f.txs[0].entries.is_empty() {
            assert_eq!(fd, FD + 42);
            0
        } else {
            assert!(
                f.txs
                    .iter()
                    .any(|t| t.entries.iter().any(|entry| entry.descriptor == fd))
            );
            fd as u64 * 101
        };
        f.reads += 1;
        if Some(thread::current().id()) != f.lane_thread {
            f.helper_reads += 1;
        }
        f.ownership();
        let code = if std::mem::take(&mut f.interrupt) {
            Some(libc::EINTR)
        } else if f.reads == f.fail_read || (message.is_some() && message == f.fail_message) {
            Some(f.read_error)
        } else {
            None
        };
        let read = if let Some(code) = code {
            set_errno(Errno(code));
            if code == 0 { 0 } else { -1 }
        } else {
            let n = if f.short == 0 { n } else { n.min(f.short) };
            // SAFETY: engine lends an exclusive scratch range of at least n bytes.
            unsafe { slice::from_raw_parts_mut(b, n) }.copy_from_slice(patterned(offset + seed, n));
            n as isize
        };
        f.in_flight -= 1;
        f.finished.extend(message);
        f.progressed = Instant::now();
        read
    });
    TURNED.notify_all();
    read
}
/// One SEND: a prepared frame of the transaction in flight, or of its
/// successor's first group, header and payload only, with the slab's key.
/// SENDs posted with no poll between them are one post of the lane loop.
unsafe extern "C" fn post_send(
    _: *mut ibv::ibv_qp,
    wr: *mut ibv::ibv_send_wr,
    _: *mut *mut ibv::ibv_send_wr,
) -> c_int {
    // SAFETY: the request the lane posted.
    let (bytes, length, key, first) = unsafe { fake::send_of(wr) };
    active(|f| {
        f.delay_phase();
        if f.phase_failure == 2 {
            set_errno(Errno(libc::EBUSY));
            return -1;
        }
        f.ownership();
        assert_eq!(key, KEY);
        let at = bytes.addr() - f.slab.as_ptr().addr();
        assert_eq!(at % S, 0, "a slot's start");
        let slot = at / S;
        // A group's messages go out only after every SEND of the group before
        // it completed: whatever is outstanding lies in this slot's bank.
        let bank = slot / D;
        assert!(f.outstanding.iter().all(|sent| sent.slot / D == bank));
        assert!(f.outstanding.len() < D);
        let id = u64_at(&f.slab[slot * S..], 8);
        let (index, current) = f.owner(id);
        assert!(current, "a frame of a request the client dropped");
        let cur = f.cur;
        {
            let t = &f.txs[index];
            assert_eq!(first, t.next, "messages leave in order");
            assert!(first < t.end, "inside the window pass");
        }
        if index == cur + 1 {
            // A successor's first group follows the final group of the pass
            // in progress, once every SEND of that pass completed; its later
            // groups wait until it is the current transaction.
            let before = &f.txs[cur];
            assert_eq!(before.next, before.end, "after the pass's final group");
            assert!(f.outstanding.iter().all(|o| o.id == id));
            assert!(first < D as u64, "only its first group");
        } else {
            assert_eq!(index, cur, "a frame of the transaction in flight");
            if !f.txs[index].promoted {
                assert!(first < D as u64);
            }
            // A promoted successor's later groups follow the pass before it.
            if first >= D as u64 && index > 0 {
                assert!(
                    f.outstanding
                        .iter()
                        .all(|o| f.txs[index].ids.contains(&o.id)),
                    "promoted before the pass ahead completed"
                );
            }
        }
        assert_eq!(u64_at(&f.slab[slot * S..], 16), first);
        f.verify(slot, id, first);
        let frame = &f.slab[slot * S..(slot + 1) * S];
        let sent = H + u32::from_be_bytes(frame[32..36].try_into().unwrap()) as usize;
        assert_eq!(length as usize, sent, "header and payload, never the rest");
        let sum = crc(&frame[..sent]);
        f.frames.push((id, first, slot, sum));
        f.outstanding.push(Outstanding {
            slot,
            sum: crc(&f.slab[slot * S..(slot + 1) * S]),
            id,
            sequence: first,
            posted: f.polls,
        });
        match f.posts.last_mut() {
            Some((last, start, count)) if f.posting => {
                assert_eq!((*last, *start + *count as u64), (id, first), "one post");
                assert_eq!(f.outstanding[f.outstanding.len() - 2].slot + 1, slot);
                *count += 1;
            }
            _ => f.posts.push((id, first, 1)),
        }
        f.posting = true;
        f.txs[index].next += 1;
        if index == cur {
            f.pass_posted += 1;
        }
        f.progressed = Instant::now();
        0
    })
}
unsafe extern "C" fn no_receive(
    _: *mut ibv::ibv_qp,
    _: *mut ibv::ibv_recv_wr,
    _: *mut *mut ibv::ibv_recv_wr,
) -> c_int {
    unreachable!("a read lane posts no receive on its own")
}
/// One poll of the send CQ: the SENDs posted more than `lag` polls before.
unsafe extern "C" fn poll_send(_: *mut ibv::ibv_cq, limit: c_int, out: *mut ibv::ibv_wc) -> c_int {
    active(|f| {
        f.delay_phase();
        f.posting = false;
        if f.phase_failure == 3 {
            return -1;
        }
        assert_eq!(limit, D as c_int, "up to one group's completions");
        f.ownership();
        f.polls += 1;
        assert!(f.polls < STUCK_POLLS, "the lane loop made no progress");
        let (polls, lag) = (f.polls, f.lag);
        let mut found = 0;
        f.outstanding.retain(|sent| {
            if polls - sent.posted <= lag {
                return true;
            }
            // SAFETY: the lane lends `limit` records, and at most a group's
            // SENDs are outstanding.
            unsafe {
                fake::complete(
                    out,
                    found,
                    ibv::IBV_WC_SUCCESS,
                    ibv::IBV_WC_SEND,
                    sent.sequence,
                    0,
                )
            };
            found += 1;
            false
        });
        if found > 0 {
            f.progressed = Instant::now();
        }
        found as c_int
    })
}
/// The lane's uplink and checks as the fixture's client and server see them.
struct Script;
impl Control for Script {
    fn poll(&mut self) -> Result<Option<Uplink>, c_int> {
        active(|f| {
            f.delay_phase();
            f.posting = false;
            if f.outstanding.is_empty() {
                f.ack_polls += 1;
            }
            if f.phase_failure == 4 {
                return Err(libc::EBUSY);
            }
            f.ownership();
            let frame = f.uplink();
            f.uplinks.extend(frame);
            Ok(frame)
        })
    }
    fn live(&self) -> Result<(), c_int> {
        active(|f| {
            f.lives += 1;
            assert!(
                f.progressed.elapsed() < STUCK,
                "the lane loop made no progress"
            );
            if f.closed == 0 { Ok(()) } else { Err(f.closed) }
        })
    }
    fn clock(&self) -> f64 {
        active(|f| {
            f.now += f.tick;
            f.now
        })
    }
    fn timeout(&self) -> f64 {
        10.
    }
    fn admit(&mut self, frame: &Uplink) -> Result<Tx, c_int> {
        active(|f| {
            let (index, current) = f.owner(frame.request);
            assert!(current && index > 0);
            assert_eq!(frame.ack_request, f.txs[index - 1].id(), "follows");
            let t = &f.txs[index];
            if t.refusal != 0 {
                return Err(t.refusal);
            }
            Ok(Tx {
                id: frame.request,
                descriptor: -1,
                offset: 0,
                length: 0,
                entries: t.entries.clone(),
                device: Some(f.advice_device),
                _fds: Vec::new(),
            })
        })
    }
    fn admitted(&self) -> bool {
        active(|f| f.admission)
    }
    fn finished(&mut self, outcome: &Finished<'_>) {
        active(|f| {
            let (error, stage) = outcome
                .failure
                .map_or((0, ""), |(error, stage)| (error, stage.to_str().unwrap()));
            f.records.push(Record {
                id: outcome.id,
                error,
                stage,
                phases: outcome.phases.clone(),
            });
        })
    }
}
fn windows(messages: u64, retry: u64) -> u64 {
    if retry == 0 {
        messages.div_ceil(W)
    } else {
        1 + (messages - retry).div_ceil(W)
    }
}
/// The first transaction's posts as (first, count).
fn posts(f: &Fixture) -> Vec<(u64, u32)> {
    f.posts
        .iter()
        .filter(|p| p.0 == 99)
        .map(|&(_, first, count)| (first, count))
        .collect()
}
#[test]
fn windows_and_retries_send_every_message_once_per_pass_in_order() {
    for messages in [1, 2, 3, 4, 12, 13, 14, 24, 25, 26, 30] {
        for lag in [0, 1, 2, 50] {
            for retry in [0, 3, 7, 11] {
                if retry >= messages.min(W) {
                    continue;
                }
                let mut f = Fixture::new(messages);
                f.lag = lag;
                f.retry = retry;
                assert_eq!(f.run(), (0, ""), "{messages} {lag} {retry}");
                assert_eq!(f.next(), messages);
                assert!(f.outstanding.is_empty());
                assert_eq!(u64::from(f.acks()), windows(messages, retry));
                if retry == 0 {
                    // Each message is read once: the next window's first group,
                    // prepared during the window's final group, is reused.
                    assert_eq!(u64::from(f.reads), messages);
                }
                assert_eq!(f.records.len(), 1);
            }
        }
    }
}
#[test]
fn messages_post_once_prepared_after_the_previous_group_completed() {
    // SENDs that complete at the next poll: each message leaves alone, as
    // soon as the lane thread prepared it.
    let mut f = batch_fixture(12);
    assert_eq!(f.run().0, 0);
    assert_eq!(posts(&f), (0..12).map(|i| (i, 1)).collect::<Vec<_>>());
    // Slow SENDs: the first group leaves part by part; every later group is
    // prepared while the one before it is on the wire, and leaves in one post
    // when that one completed.
    let whole = [(0, 1), (1, 1), (2, 1), (3, 3), (6, 3), (9, 3)];
    let mut f = batch_fixture(12);
    f.lag = 50;
    assert_eq!(f.run().0, 0);
    assert_eq!(posts(&f), whole);
    let mut f = Fixture::new(26);
    f.lag = 50;
    assert_eq!(f.run().0, 0);
    let mut expected = whole.to_vec();
    expected.extend([(12, 3), (15, 3), (18, 3), (21, 3), (24, 2)]);
    assert_eq!(posts(&f), expected);
    assert_eq!((f.acks(), f.reads), (3, 26));
    // A retry pass starts cold, from the message the client asked for.
    let mut f = batch_fixture(12);
    f.lag = 50;
    f.batch_retry = Some(4);
    f.batch_retries = 1;
    assert_eq!(f.run().0, 0);
    expected = whole.to_vec();
    expected.extend([(4, 1), (5, 1), (6, 1), (7, 3), (10, 2)]);
    assert_eq!(posts(&f), expected);
}
#[test]
fn a_failed_part_drains_its_group_and_fails_the_transfer() {
    // (failing pread, SEND lag, posts made, preads)
    for (fail, lag, expected, reads) in [
        (1, 0, &[][..], 1),
        (2, 0, &[(0, 1)][..], 2),
        (3, 50, &[(0, 1), (1, 1)][..], 3),
        // Message 4 fails while the first group is on the wire; message 3
        // still leaves once that group completed.
        (5, 50, &[(0, 1), (1, 1), (2, 1), (3, 1)][..], 5),
    ] {
        let mut f = batch_fixture(12);
        f.fail_read = fail;
        f.lag = lag;
        assert_eq!(f.run(), (libc::EIO, "read_prepare"));
        assert!(f.outstanding.is_empty(), "posted parts complete first");
        assert_eq!((&posts(&f)[..], f.reads, f.acks()), (expected, reads, 0));
    }
    // A stop interrupting a pread fails the part.
    let mut f = Fixture::new(26);
    f.interrupt = true;
    f.cancel = true;
    assert_eq!(f.run(), (libc::EINTR, "read_prepare"));
    assert!(f.posts.is_empty());
    // A short final pread is an I/O error, never a short frame.
    let mut f = Fixture::new(3);
    f.fail_read = 3;
    f.read_error = 0;
    assert_eq!(f.run().0, libc::EIO);
    assert_eq!(posts(&f), [(0, 1), (1, 1)]);
}
#[test]
fn a_failed_next_window_group_fails_only_once_it_is_needed() {
    // Message 12's pread, the next window's first, fails during window 0.
    let mut f = Fixture::new(26);
    f.lag = 50;
    f.fail_read = 13;
    assert_eq!(f.run(), (libc::EIO, "read_prepare"));
    assert_eq!((f.acks(), f.next()), (1, 12));
    assert!(f.outstanding.is_empty());
    // The window's retry discards it: the transfer succeeds.
    let mut f = Fixture::new(26);
    f.lag = 50;
    f.fail_read = 13;
    f.retry = 9;
    assert_eq!(f.run().0, 0);
    assert_eq!((f.acks(), f.next()), (3, 26));
}
#[test]
fn ack_failures_and_rejections_end_the_transfer() {
    for batch in [false, true] {
        let fixture = || {
            if batch {
                batch_fixture(12)
            } else {
                Fixture::new(26)
            }
        };
        // An ACK for another request is a protocol error.
        let mut f = fixture();
        f.wrong_identity = true;
        assert_eq!(f.run(), (libc::EPROTO, "read_uplink"));
        let mut f = fixture();
        f.wrong_sequence = true;
        assert_eq!(f.run(), (libc::EPROTO, "read_ack_rejected"));
        assert!(f.outstanding.is_empty());
    }
    let mut f = batch_fixture(12);
    f.batch_retry = Some(5);
    f.batch_retries = 4;
    assert_eq!(f.run(), (libc::EBADMSG, "read_ack_rejected"));
    assert_eq!(f.acks(), 4);
}
#[test]
fn send_and_ack_waits_end_with_the_lane_or_their_deadline() {
    // SENDs that never complete: liveness is checked once per CHECK_POLLS
    // empty polls, and the deadline runs from the post that left SENDs
    // outstanding. Parts helpers still prepare for the next group are waited
    // for on the way out.
    for helpers in [0, 2] {
        let mut f = batch_fixture(12);
        f.helpers = helpers;
        f.lag = u32::MAX;
        f.closed = libc::ECONNRESET;
        assert_eq!(f.run(), (libc::ECONNRESET, "read_send_completion"));
        assert_eq!(f.lives, 1);
        let mut f = batch_fixture(12);
        f.helpers = helpers;
        f.lag = u32::MAX;
        f.tick = 1.;
        assert_eq!(f.run(), (libc::ETIMEDOUT, "read_send_completion"));
        // Waiting for a helper before the first post checks liveness too.
        if helpers == 0 {
            assert!((10..=12).contains(&f.lives), "{}", f.lives);
        }
    }
    // Preparing a part is no SEND wait: a pread slower than the deadline
    // between two posts, with nothing outstanding, fails in neither setting.
    for helpers in [0, 2] {
        let mut f = batch_fixture(3);
        f.helpers = helpers;
        f.tick = 1.;
        f.delays = vec![(1, 300)];
        assert_eq!(f.run(), (0, ""));
        assert_eq!((f.next(), f.acks()), (3, 1));
    }
    // A failed part's drain ends the same way.
    let mut f = batch_fixture(12);
    f.lag = u32::MAX;
    f.fail_read = 2;
    f.closed = libc::ECONNRESET;
    assert_eq!(f.run(), (libc::ECONNRESET, "read_send_completion"));
    assert_eq!(posts(&f), [(0, 1)]);
    // A pass whose ACK never comes: the lane ends with TLS, or once the ACK
    // is a timeout late after the pass's last completion.
    for (closed, expected) in [(libc::ECONNRESET, libc::ECONNRESET), (0, libc::ETIMEDOUT)] {
        let mut f = batch_fixture(4);
        f.txs[0].end = 5;
        f.closed = closed as c_int;
        f.tick = 1.;
        assert_eq!(f.run(), (expected as c_int, "read_uplink"));
        assert!(f.outstanding.is_empty());
        assert_eq!(f.acks(), 0);
    }
}
#[test]
fn preparation_short_reads_stripes_preserve_unsent_padding_and_disjoint_banks() {
    for striped in [false, true] {
        let mut f = Fixture::new(3);
        f.length = 2 * P as u64 + if striped { 57 } else { 137 };
        f.short = 65536;
        f.interrupt = true;
        if striped {
            f.offset = TLShareReadStripeBytes as u64 - 137;
            f.lanes = 2;
            f.lane = 1;
        }
        let length = f.length;
        let offset = f.offset;
        let c = f.context();
        // SAFETY: both banks are idle, scratch is disjoint and all callbacks are synchronous.
        let c = unsafe { checked(&c) }.unwrap();
        let tx = Tx {
            id: 99,
            descriptor: FD + 42,
            offset,
            length,
            entries: Vec::new(),
            device: None,
            _fds: Vec::new(),
        };
        let t = Transfer::new(c, tx, 0).ok().unwrap();
        for part in &t.parts(0, D as u32, 1).unwrap() {
            assert_eq!(t.fill_part(part), Ok(()));
        }
        assert!(f.slab[..S * D].iter().all(|b| *b == 0xa5));
        for i in 0..D {
            f.verify(D + i, 99, i as u64);
            let bytes = (length - i as u64 * P as u64).min(P as u64) as usize;
            let slot = &f.slab[(D + i) * S..(D + i + 1) * S];
            assert!(slot[H + bytes..].iter().all(|b| *b == 0xa5));
        }
        assert!(f.reads > D as u32 + 1);
        // A group always fills its bank from the first slot.
        let parts = t.parts(1, 1, 0).unwrap();
        assert_eq!(parts[0].slot, 0);
        assert_eq!(t.fill_part(&parts[0]), Ok(()));
        f.verify(0, 99, 1);
        assert!(t.parts(0, 0, 0).is_err());
        assert!(t.parts(0, D as u32, 2).is_err());
        assert!(t.parts(0, D as u32 + 1, 0).is_err());
        // Past the end of the read.
        assert!(t.parts(2, 2, 0).is_err());
    }
}
#[test]
fn malformed_contexts_do_not_touch_storage() {
    let mut f = Fixture::new(3);
    let c = f.context();
    for fault in 0..6 {
        let mut bad = ReadContext { ..c };
        match fault {
            0 => bad.message_bytes = 0,
            1 => bad.staging = bad.slab,
            2 => bad.staging_bytes = P,
            3 => bad.depth = D as u32 - 1,
            4 => bad.slab_bytes = S * (2 * D - 1),
            _ => {}
        }
        // SAFETY: invalid fields are rejected before I/O; the short-scratch case still has real allocations.
        let checked = unsafe { checked(if fault == 5 { ptr::null() } else { &bad }) };
        assert_eq!(checked.err(), Some(libc::EINVAL));
    }
    // A READ out of range, or an empty one, is rejected too.
    // SAFETY: the context is valid; nothing is read.
    let c = unsafe { checked(&c) }.unwrap();
    for (offset, length) in [(0, 0), (1, i64::MAX as u64), (i64::MAX as u64, 2)] {
        let tx = Tx {
            id: 99,
            descriptor: FD + 42,
            offset,
            length,
            entries: Vec::new(),
            device: None,
            _fds: Vec::new(),
        };
        assert_eq!(Transfer::new(c, tx, 0).err(), Some(libc::EINVAL));
    }
    f.deactivate();
    assert_eq!(f.reads, 0);
}

/// What a lane put on the wire: its result, every posted message with its
/// slot and bytes, its ACKs, where the stream stopped, what it left
/// outstanding and, when every message is read once, its preads.
#[derive(Debug, PartialEq)]
struct Outcome {
    error: c_int,
    stage: &'static str,
    frames: Vec<(u64, u64, usize, u32)>,
    acks: u32,
    next: u64,
    reads: u32,
    /// SENDs the lane left outstanding.
    outstanding: usize,
}
fn outcome(f: &mut Fixture) -> Outcome {
    let once = f.retry == 0 && f.batch_retry.is_none() && f.fail_message.is_none();
    let (error, stage) = f.run();
    let mut frames = std::mem::take(&mut f.frames);
    if f.txs.len() > 1 {
        // A chain's bank for a successor's group depends on whether the
        // group ahead was still on the wire when it arrived.
        frames.iter_mut().for_each(|frame| frame.2 = 0);
    }
    Outcome {
        error,
        stage,
        frames,
        acks: f.acks(),
        next: f.next(),
        reads: if once { f.reads } else { 0 },
        outstanding: f.outstanding.len(),
    }
}
#[test]
fn helpers_prepare_the_frames_the_lane_thread_prepares() {
    // The same slots, headers and payloads leave in the same order whether
    // the lane thread prepares every message or helpers prepare most.
    let mut scenarios: Vec<Box<dyn Fn() -> Fixture>> = Vec::new();
    for messages in [1, 3, 4, 12, 13, 26] {
        for lag in [0, 50] {
            for retry in [0, 7] {
                if retry < messages.min(W) {
                    scenarios.push(Box::new(move || {
                        let mut f = Fixture::new(messages);
                        f.lag = lag;
                        f.retry = retry;
                        f
                    }));
                }
            }
        }
    }
    for count in [1, 3, 4, 12] {
        for striped in [false, true] {
            for retry in [None, Some(0), Some(count as u64 - 1)] {
                scenarios.push(Box::new(move || {
                    let mut f = batch_fixture(count);
                    if striped {
                        f.lanes = 4;
                        f.lane = 3;
                    }
                    f.lag = 1;
                    f.batch_retry = retry;
                    f.batch_retries = 3;
                    f
                }));
            }
        }
    }
    // A failed message: the ones before it leave, then the transfer fails;
    // message 12 is the next window's, read ahead of the first window's ACK.
    for (messages, fail) in [(12, 0), (12, 1), (12, 4), (12, 11), (26, 12), (26, 13)] {
        scenarios.push(Box::new(move || {
            let mut f = if messages == 12 {
                batch_fixture(12)
            } else {
                Fixture::new(messages)
            };
            f.lag = 50;
            f.fail_message = Some(fail);
            f
        }));
    }
    // Chains: successors of 1, 3, 4 and 12 entries, sent early or late.
    for (count, lead) in [(1, 0), (3, 10), (4, 11), (12, 12), (2, u64::MAX)] {
        for lag in [0, 50] {
            scenarios.push(Box::new(move || {
                let mut f = batch_fixture(12);
                f.lag = lag;
                f.successor(count, lead);
                f.successor(4, 2);
                f
            }));
        }
    }
    for scenario in &scenarios {
        let lane = outcome(&mut scenario());
        let mut f = scenario();
        f.helpers = 2;
        assert_eq!(lane, outcome(&mut f));
    }
}
#[test]
fn parts_leave_in_index_order_whatever_order_they_finish() {
    // Message 2 is read first, then 0, then 1: the three leave as 0, 1, 2.
    // The lane thread can read one of them at most, since its read waits for
    // another's.
    let mut f = batch_fixture(3);
    f.helpers = 2;
    f.order = vec![2, 0, 1];
    let (result, phases) = f.measured();
    assert_eq!(result, Ok(()));
    assert_eq!(f.finished, [2, 0, 1]);
    let sent: Vec<_> = f.frames.iter().map(|&(_, sequence, ..)| sequence).collect();
    assert_eq!(sent, [0, 1, 2]);
    assert_eq!((phases.prepare_calls, phases.helper_parts), (1, 2));
    assert_eq!(f.helper_reads, 2);
}
#[test]
fn a_failed_part_ends_the_fill_and_joins_its_helpers() {
    // Message 1 fails while message 0's SEND is outstanding and message 2 is
    // still being read: message 0's SEND completes, then the transfer fails,
    // only once every pread returned (Fixture::measured checks that none is
    // in flight). SENDs complete 10 000 polls after their post, and with
    // helpers message 0 is read only after message 1: the failure is seen
    // with message 0's SEND outstanding.
    for helpers in [0, 2] {
        let mut f = batch_fixture(3);
        f.helpers = helpers;
        f.fail_message = Some(1);
        f.lag = 10_000;
        if helpers > 0 {
            f.order = vec![1, 0];
        }
        f.delays = vec![(1, 20), (2, 200)];
        assert_eq!(f.run(), (libc::EIO, "read_prepare"));
        assert_eq!(posts(&f), [(0, 1)]);
        assert!(f.outstanding.is_empty());
    }
    // A retry discards the next window's first group while a helper may still
    // read it: the retry pass reuses its staging only after that read.
    let mut f = Fixture::new(26);
    f.helpers = 2;
    f.lag = 50;
    f.retry = 7;
    f.delays = vec![(13, 100)];
    assert_eq!(f.run().0, 0);
    assert_eq!((u64::from(f.acks()), f.next()), (windows(26, 7), 26));
}

fn batch_fixture(count: usize) -> Fixture {
    let mut f = Fixture::new(count as u64);
    *f.batch() = (0..count)
        .map(|index| BatchEntry {
            descriptor: FD + 41 + (index % 3) as c_int,
            offset: TLShareReadStripeBytes as u64 - 11 + index as u64 * 31,
            length: [1, 4096, P as u32][index % 3],
        })
        .collect();
    f
}

/// Each phase's time includes every callback of that phase: the fixture
/// sleeps 1 ms inside each, failed ones included, and the partition is exact.
/// Helpers' preads count apart, in no phase.
fn assert_exclusive_phases(f: &Fixture, p: &ServerReadPhases) {
    assert_eq!(p.helper_parts, u64::from(f.helper_reads));
    assert_eq!(
        [
            p.prepare_calls + p.helper_parts,
            p.send_posts,
            p.send_polls,
            p.ack_polls
        ],
        [
            u64::from(f.reads),
            f.posts.len() as u64 + u64::from(f.phase_failure == 2),
            u64::from(f.polls) + u64::from(f.phase_failure == 3),
            u64::from(f.ack_polls),
        ]
    );
    assert_eq!(
        p.total_ns,
        p.prepare_ns + p.post_ns + p.send_poll_ns + p.ack_poll_ns + p.overhead_ns
    );
    for (calls, ns) in [
        (p.prepare_calls, p.prepare_ns),
        (p.send_posts, p.post_ns),
        (p.send_polls, p.send_poll_ns),
        (p.ack_polls, p.ack_poll_ns),
    ] {
        if calls == 0 {
            assert_eq!(ns, 0);
        } else {
            assert!(
                ns >= calls * 1_000_000,
                "phase omitted a callback: {ns} ns for {calls} calls"
            );
        }
    }
}

#[test]
fn server_phases_partition_lane_time_without_double_counting() {
    for helpers in [0, 2] {
        let mut ordinary = Fixture::new(26);
        ordinary.helpers = helpers;
        ordinary.phase_delay = true;
        ordinary.lag = 1;
        let (result, phases) = ordinary.measured();
        assert_eq!(result, Ok(()));
        assert_exclusive_phases(&ordinary, &phases);
        for retry in [false, true] {
            let mut batch = batch_fixture(12);
            batch.helpers = helpers;
            batch.phase_delay = true;
            batch.batch_retry = retry.then_some(5);
            batch.batch_retries = 1;
            let (result, phases) = batch.measured();
            assert_eq!(result, Ok(()));
            assert_exclusive_phases(&batch, &phases);
            assert_eq!(
                phases.prepare_calls + phases.helper_parts,
                if retry { 19 } else { 12 }
            );
            if helpers == 0 {
                assert_eq!(phases.helper_parts, 0);
            }
        }
    }
    // A chain: each transaction's record covers its own turn as the lane's
    // current one, so their totals add up to the lane's busy time.
    let mut f = batch_fixture(12);
    f.lag = 1;
    f.successor(5, 10);
    f.successor(3, 1);
    let started = Instant::now();
    let (result, _) = f.measured();
    let busy = read_profile::elapsed_ns(started);
    assert_eq!(result, Ok(()));
    let ids: Vec<_> = f.records.iter().map(|r| (r.id, r.error)).collect();
    assert_eq!(ids, [(99, 0), (100, 0), (101, 0)]);
    let total: u64 = f.records.iter().map(|r| r.phases.total_ns).sum();
    assert!(total <= busy);
    for r in &f.records {
        let p = &r.phases;
        assert_eq!(
            p.total_ns,
            p.prepare_ns + p.post_ns + p.send_poll_ns + p.ack_poll_ns + p.overhead_ns
        );
    }
    // Every message of the chain was prepared once, by one of the three.
    let prepared: u64 = f
        .records
        .iter()
        .map(|r| r.phases.prepare_calls + r.phases.helper_parts)
        .sum();
    assert_eq!(prepared, 20);
}

#[test]
fn server_phases_keep_failed_callbacks() {
    // A failed post, poll and uplink poll, each counted in its own phase.
    for fault in [2, 3, 4] {
        let mut f = batch_fixture(12);
        f.phase_delay = true;
        f.phase_failure = fault;
        let (result, phases) = f.measured();
        // A failed poll of the send CQ is EIO, whatever the provider left.
        let error = if fault == 3 { libc::EIO } else { libc::EBUSY };
        assert_eq!(result, Err(error as c_int));
        assert_exclusive_phases(&f, &phases);
    }
    // A failed part, after the parts before it were posted and drained.
    let mut f = batch_fixture(12);
    f.phase_delay = true;
    f.fail_read = 5;
    let (result, phases) = f.measured();
    assert_eq!(result, Err(libc::EIO));
    assert!(f.outstanding.is_empty());
    assert_exclusive_phases(&f, &phases);
}

/// A finished transaction's phases.
fn record(f: &Fixture, id: u64) -> &ServerReadPhases {
    &f.records.iter().find(|r| r.id == id).unwrap().phases
}
/// Its successors: admitted, ready at the final completion, abandoned.
fn successors(f: &Fixture, id: u64) -> (u64, u64, u64) {
    let p = record(f, id);
    (p.successors, p.successors_ready, p.successors_abandoned)
}

#[test]
fn successors_count_in_the_record_of_the_transaction_they_follow() {
    // Each successor is taken while the final group of the batch ahead is on
    // the wire: its first part is prepared before that group completed.
    let mut f = batch_fixture(12);
    f.lag = 50;
    f.successor(12, 9);
    f.successor(4, 9);
    assert_eq!(f.run(), (0, ""));
    assert_eq!(successors(&f, 99), (1, 1, 0));
    assert_eq!(successors(&f, 100), (1, 1, 0));
    assert_eq!(successors(&f, 101), (0, 0, 0));
    assert!(record(&f, 99).boundary_ns > 0 && record(&f, 100).boundary_ns > 0);
    assert_eq!(record(&f, 101).boundary_ns, 0);
    // A late successor, taken once the batch ahead completed: the uplink
    // poll that takes it, its first part's pread and its post, 1 ms each,
    // lie inside the boundary.
    let mut f = batch_fixture(4);
    f.lag = 50;
    f.phase_delay = true;
    f.successor(3, u64::MAX);
    assert_eq!(f.run(), (0, ""));
    assert_eq!(successors(&f, 99), (1, 0, 0));
    assert!(record(&f, 99).boundary_ns >= 3_000_000);
    // A successor whose first group is its whole first pass completes it
    // before the ACK ahead of it is acted on: the boundary to the successor
    // after it counts from there.
    for count in [1, 3] {
        let mut f = batch_fixture(count);
        f.lag = 50;
        f.late_ack = true;
        f.successor(count, 0);
        f.successor(count, 0);
        assert_eq!(f.run(), (0, ""));
        assert_eq!(successors(&f, 100).0, 1);
        assert!(record(&f, 99).boundary_ns > 0 && record(&f, 100).boundary_ns > 0);
    }
    // A retry of the pass ahead drops its successor after its first group;
    // the client sends it again in the retry pass, which it follows too.
    let mut f = batch_fixture(12);
    f.lag = 50;
    f.batch_retry = Some(5);
    f.batch_retries = 1;
    f.successor(12, 10);
    assert_eq!(f.run(), (0, ""));
    assert_eq!(successors(&f, 99), (2, 2, 1));
    assert!(record(&f, 99).boundary_ns > 0);
    assert_eq!(successors(&f, 200), (0, 0, 0));
    // A refused successor is no transaction.
    let mut f = batch_fixture(12);
    f.lag = 50;
    f.successor(3, 10).refusal = libc::EIO;
    assert_eq!(f.run(), (0, ""));
    assert_eq!(successors(&f, 99), (0, 0, 0));
    assert_eq!(record(&f, 99).boundary_ns, 0);
    // With helpers, whether the first part is ready depends on their timing.
    for lead in [9, u64::MAX] {
        let mut f = batch_fixture(12);
        f.lag = 50;
        f.helpers = 2;
        f.successor(12, lead);
        assert_eq!(f.run(), (0, ""));
        let (admitted, ready, abandoned) = successors(&f, 99);
        assert_eq!((admitted, abandoned), (1, 0));
        assert!(ready <= 1 && (lead == 9 || ready == 0));
        assert!(record(&f, 99).boundary_ns > 0);
    }
}

#[test]
fn the_cold_first_post_counts_from_the_take() {
    // The idle lane took the first transaction 5 ms before serving it, and
    // checked it meanwhile.
    for batch in [false, true] {
        let mut f = if batch {
            batch_fixture(12)
        } else {
            Fixture::new(26)
        };
        f.preflight = Duration::from_millis(5);
        let (result, phases) = f.measured();
        assert_eq!(result, Ok(()));
        assert!(phases.cold_first_post_ns >= 5_000_000);
    }
    // A successor was not taken by an idle lane.
    let mut f = batch_fixture(12);
    f.preflight = Duration::from_millis(5);
    f.successor(12, 9);
    assert_eq!(f.run(), (0, ""));
    assert!(record(&f, 99).cold_first_post_ns >= 5_000_000);
    assert_eq!(record(&f, 100).cold_first_post_ns, 0);
    // A transaction that fails before its first post has none.
    let mut f = batch_fixture(3);
    f.preflight = Duration::from_millis(5);
    f.fail_message = Some(0);
    let (result, phases) = f.measured();
    assert_eq!(result, Err(libc::EIO));
    assert!(f.posts.is_empty());
    assert_eq!(phases.cold_first_post_ns, 0);
}
#[test]
fn batch_frames_keep_entry_identity_and_retry_any_uncommitted_entry() {
    for count in [1, 2, 3, 4, 12] {
        for striped in [false, true] {
            for retry in [None, Some(0), Some((count - 1) as u64)] {
                let mut f = batch_fixture(count);
                if striped {
                    f.lanes = 4;
                    f.lane = 3;
                }
                f.batch_retry = retry;
                f.batch_retries = 3;
                assert_eq!(f.run(), (0, ""));
                assert_eq!(f.acks(), if retry.is_some() { 4 } else { 1 });
                assert!(f.outstanding.is_empty());
            }
        }
    }
}
#[test]
fn batch_invalid_final_entry_rejects_before_any_dma_or_pread() {
    for fault in 0..4 {
        let mut f = batch_fixture(12);
        let last = f.batch().last_mut().unwrap();
        match fault {
            0 => last.descriptor = -1,
            1 => last.length = 0,
            2 => last.length = P as u32 + 1,
            _ => last.offset = i64::MAX as u64,
        }
        assert_eq!(f.run(), (libc::EINVAL, "read_batch_prepare"));
        assert_eq!((f.reads, f.acks(), f.next()), (0, 0, 0));
        assert!(f.slab.iter().all(|byte| *byte == 0xa5));
    }
}

#[test]
fn a_successor_follows_the_final_group_of_the_pass_in_progress() {
    for (lag, late_ack) in [(0, false), (1, false), (50, false), (1, true), (50, true)] {
        for helpers in [0, 2] {
            // Taken while the batch's final group is on the wire, at most
            // three frames from its end: its first group is prepared in the
            // free bank and leaves right after that group completed; its
            // second only once it is the current transaction, which a late
            // ACK shows.
            let mut f = batch_fixture(12);
            f.lag = lag;
            f.late_ack = late_ack;
            f.helpers = helpers;
            f.successor(12, 9);
            assert_eq!(f.run(), (0, ""), "lag {lag} helpers {helpers}");
            let order: Vec<_> = f.posts.iter().map(|p| p.0).collect();
            let switch = order.iter().position(|&id| id == 100).unwrap();
            assert!(order[..switch].iter().all(|&id| id == 99));
            assert!(order[switch..].iter().all(|&id| id == 100));
            let kinds: Vec<_> = f.uplinks.iter().map(|u| u.kind).collect();
            assert_eq!(
                kinds,
                [
                    TLShareUplinkBatch,
                    TLShareUplinkReadAck,
                    TLShareUplinkReadAck
                ]
            );
            let ids: Vec<_> = f.records.iter().map(|r| (r.id, r.error)).collect();
            assert_eq!(ids, [(99, 0), (100, 0)]);
            assert_eq!(f.txs[1].next, 12);
            // Every message was read once.
            assert_eq!(f.reads, 24);
        }
    }
    // A late successor, taken after the batch's final completion: its first
    // group still leaves part by part.
    let mut f = batch_fixture(4);
    f.lag = 50;
    f.successor(3, u64::MAX);
    assert_eq!(f.run(), (0, ""));
    let late: Vec<_> = f
        .posts
        .iter()
        .filter(|p| p.0 == 100)
        .map(|p| (p.1, p.2))
        .collect();
    assert_eq!(late, [(0, 1), (1, 1), (2, 1)]);
    // Chains of 1, 2, 3 and 4 entries, each sent at once once accepted.
    for count in [1, 2, 3, 4] {
        let mut f = batch_fixture(count);
        f.lag = 1;
        for _ in 0..4 {
            f.successor(count, 1);
        }
        assert_eq!(f.run(), (0, ""), "{count}");
        assert_eq!(f.records.len(), 5);
        assert!(f.records.iter().all(|r| r.error == 0));
    }
}

#[test]
fn an_early_ack_waits_for_the_pass_and_the_successor_first_group() {
    // The client's ACK is taken while the pass's SENDs are outstanding (it
    // goes once the pass's frames were posted): it is acted on only once
    // they completed, and after the successor's first group went out.
    let mut f = batch_fixture(6);
    f.lag = 200;
    f.successor(6, 6);
    assert_eq!(f.run(), (0, ""));
    let order: Vec<_> = f.posts.iter().map(|p| (p.0, p.1, p.2)).collect();
    assert_eq!(
        order,
        [
            (99, 0, 1),
            (99, 1, 1),
            (99, 2, 1),
            (99, 3, 3),
            (100, 0, 3),
            (100, 3, 3)
        ]
    );
    assert!(
        f.ack_outstanding[0] > 0,
        "the ACK went before the completions"
    );
    let ids: Vec<_> = f.records.iter().map(|r| (r.id, r.error)).collect();
    assert_eq!(ids, [(99, 0), (100, 0)]);
}

#[test]
fn a_failed_pass_drops_its_successor_after_its_first_group() {
    for (count, lead) in [(12, 10), (2, 11), (4, 12), (12, u64::MAX)] {
        for lag in [0, 50] {
            // The client finds entry 5 bad with the successor sent: its first
            // group still goes, then the batch's suffix from 5, then the
            // successor again under a new ID, which becomes current.
            let mut f = batch_fixture(12);
            f.lag = lag;
            f.batch_retry = Some(5);
            f.batch_retries = 1;
            f.successor(count, lead);
            assert_eq!(f.run(), (0, ""), "{count} {lead} {lag}");
            let order: Vec<_> = f.posts.iter().map(|p| p.0).collect();
            let dropped = order.iter().position(|&id| id == 100).unwrap();
            let resent = order.iter().position(|&id| id == 200).unwrap();
            assert!(order[..dropped].iter().all(|&id| id == 99));
            assert!(order[dropped..resent].contains(&99));
            let first = (count as u64).min(3);
            let posted: u64 = f
                .posts
                .iter()
                .filter(|p| p.0 == 100)
                .map(|p| p.2 as u64)
                .sum();
            assert_eq!(posted, first, "only the dropped successor's first group");
            assert!(order[resent..].iter().all(|&id| id == 200));
            let ids: Vec<_> = f.records.iter().map(|r| (r.id, r.error)).collect();
            assert_eq!(ids, [(99, 0), (200, 0)]);
            assert_eq!(f.acks(), 2);
        }
    }
}

#[test]
fn a_promoted_successor_retries_from_fresh_fills() {
    for bad in [0, 1, 4] {
        // The successor fails verification at entry `bad` once promoted:
        // nothing prepared for its failed pass is reused, and every frame of
        // its retry pass carries its own header.
        let mut f = batch_fixture(12);
        f.lag = 50;
        f.helpers = 2;
        f.successor(6, 9).retries = [bad].into();
        f.successor(2, 1);
        assert_eq!(f.run(), (0, ""), "{bad}");
        let sent: u64 = f
            .posts
            .iter()
            .filter(|p| p.0 == 100)
            .map(|p| p.2 as u64)
            .sum();
        assert_eq!(sent, 6 + 6 - bad);
        assert_eq!(f.txs[1].acks, 2);
        // The successor's own successor went in its failed pass: dropped
        // after its first group, then resent under a new ID.
        let ids: Vec<_> = f.records.iter().map(|r| (r.id, r.error)).collect();
        assert_eq!(ids, [(99, 0), (100, 0), (201, 0)]);
        // Each pass prepared its messages afresh, each once.
        assert_eq!(u64::from(f.reads), 12 + 6 + (6 - bad) + 2 + 2);
    }
}

#[test]
fn a_refused_successor_fills_its_first_group_and_the_lane_goes_idle() {
    for status in [libc::EBADF, libc::EIO, libc::ENOTSUP] {
        for count in [1, 2, 3, 12] {
            let mut f = batch_fixture(12);
            f.lag = 1;
            f.successor(count, 10).refusal = status as c_int;
            assert_eq!(f.run(), (0, ""));
            let refused: Vec<_> = f
                .frames
                .iter()
                .filter(|frame| frame.0 == 100)
                .map(|frame| frame.1)
                .collect();
            assert_eq!(refused, (0..count.min(3) as u64).collect::<Vec<_>>());
            // The batch finished; the refusal is no read failure.
            let ids: Vec<_> = f.records.iter().map(|r| (r.id, r.error)).collect();
            assert_eq!(ids, [(99, 0)]);
            assert!(f.outstanding.is_empty());
        }
    }
    // Revoked admission refuses with EACCES: the lane ends once the batch's
    // ACK was consumed, after the batch finished on success.
    let mut f = batch_fixture(12);
    f.successor(3, 10).refusal = libc::EACCES;
    assert_eq!(f.measured().0, Err(libc::EACCES));
    let ids: Vec<_> = f.records.iter().map(|r| (r.id, r.error)).collect();
    assert_eq!(ids, [(99, 0)]);
    assert!(f.outstanding.is_empty());
    // On a retry, the batch is not served again.
    let mut f = batch_fixture(12);
    f.batch_retry = Some(5);
    f.batch_retries = 1;
    f.successor(3, 10).refusal = libc::EACCES;
    assert_eq!(f.measured().0, Err(libc::EACCES));
    assert_eq!(f.acks(), 1);
    let sent: u32 = posts(&f).iter().map(|p| p.1).sum();
    assert_eq!(sent, 12, "no suffix after the retry ACK");
    assert!(f.outstanding.is_empty());
    let ids: Vec<_> = f.records.iter().map(|r| (r.id, r.error)).collect();
    assert_eq!(ids, [(99, libc::EACCES)]);
}

#[test]
fn admission_revoked_at_promotion_ends_the_lane() {
    let mut f = batch_fixture(12);
    f.lag = 50;
    f.admission = false;
    f.successor(12, 9);
    assert_eq!(f.measured().0, Err(libc::EACCES));
    // The batch finished; its successor's first group may have left, never
    // its second.
    let ids: Vec<_> = f.records.iter().map(|r| (r.id, r.error)).collect();
    assert_eq!(ids, [(99, 0)]);
    assert!(f.posts.iter().all(|p| p.0 == 99 || p.1 < 3));
}

#[test]
fn stray_uplink_frames_end_the_lane() {
    let batch = |follows: u64, request: u64| {
        let mut frame = Uplink {
            kind: TLShareUplinkBatch,
            ack_request: follows,
            request,
            count: 1,
            ..Uplink::default()
        };
        frame.entries[0] = crate::protocol::ReadBatchEntry {
            handle: 41,
            offset: 0,
            length: 1,
        };
        frame
    };
    let ack = Uplink {
        kind: TLShareUplinkReadAck,
        ack_request: 98,
        ack_next: 1,
        ..Uplink::default()
    };
    let write = Uplink {
        kind: protocol::TLShareUplinkWrite,
        request: 300,
        handle: 1,
        length: 1,
        ..Uplink::default()
    };
    // A BATCH during a READ, a BATCH naming another predecessor or none, an
    // ACK for another request and a WRITE mid-transaction.
    for (read, frame) in [
        (true, batch(99, 300)),
        (false, batch(98, 300)),
        (false, batch(0, 300)),
        (false, ack),
        (false, write),
    ] {
        let mut f = if read {
            Fixture::new(26)
        } else {
            batch_fixture(12)
        };
        f.lag = 50;
        f.stray = Some((4, frame));
        assert_eq!(f.run(), (libc::EPROTO, "read_uplink"));
        assert_eq!(f.acks(), 0);
    }
    // A second BATCH in one pass.
    let mut f = batch_fixture(12);
    f.lag = 50;
    f.successor(3, 4);
    f.stray = Some((6, batch(99, 300)));
    assert_eq!(f.run(), (libc::EPROTO, "read_uplink"));
}

thread_local! {
    /// The refusal's posts, as (first message, messages, first slot), and
    /// the SENDs posted since the last poll.
    static REFUSED: std::cell::RefCell<Vec<(u64, u32, u32)>> = const {std::cell::RefCell::new(Vec::new())};
    static REFUSAL_SENDS: std::cell::RefCell<Vec<u64>> = const {std::cell::RefCell::new(Vec::new())};
    static REFUSAL_POSTING: std::cell::Cell<bool> = const {std::cell::Cell::new(false)};
    static REFUSAL_SLAB: std::cell::Cell<usize> = const {std::cell::Cell::new(0)};
}
unsafe extern "C" fn refusal_post(
    _: *mut ibv::ibv_qp,
    wr: *mut ibv::ibv_send_wr,
    _: *mut *mut ibv::ibv_send_wr,
) -> c_int {
    // SAFETY: the request the refusal posted.
    let (bytes, _, key, sequence) = unsafe { fake::send_of(wr) };
    assert_eq!(key, KEY);
    let slot = ((bytes.addr() - REFUSAL_SLAB.get()) / S) as u32;
    REFUSED.with(|r| {
        let mut posts = r.borrow_mut();
        match posts.last_mut() {
            Some((first, count, start)) if REFUSAL_POSTING.get() => {
                assert_eq!((*first + *count as u64, *start + *count), (sequence, slot));
                *count += 1;
            }
            _ => posts.push((sequence, 1, slot)),
        }
    });
    REFUSAL_POSTING.set(true);
    REFUSAL_SENDS.with(|s| s.borrow_mut().push(sequence));
    0
}
/// Completes every refusal frame at the first poll, unless the lane closed.
unsafe extern "C" fn refusal_poll(
    _: *mut ibv::ibv_cq,
    limit: c_int,
    out: *mut ibv::ibv_wc,
) -> c_int {
    let polls = REFUSAL_POLLS.with(|p| {
        p.set(p.get() + 1);
        p.get()
    });
    assert!(polls < STUCK_POLLS, "the refusal made no progress");
    REFUSAL_POSTING.set(false);
    if STALLED.with(std::cell::Cell::get) {
        return 0;
    }
    let sends = REFUSAL_SENDS.with(|s| std::mem::take(&mut *s.borrow_mut()));
    assert!(sends.len() <= limit as usize);
    for (index, &sequence) in sends.iter().enumerate() {
        // SAFETY: the refusal lends `limit` records.
        unsafe {
            fake::complete(
                out,
                index,
                ibv::IBV_WC_SUCCESS,
                ibv::IBV_WC_SEND,
                sequence,
                0,
            )
        };
    }
    sends.len() as c_int
}
thread_local! {
    static STALLED: std::cell::Cell<bool> = const {std::cell::Cell::new(false)};
    static REFUSAL_POLLS: std::cell::Cell<u32> = const {std::cell::Cell::new(0)};
}
/// A refusal's lane: its two banks, scratch it never reads into, and a
/// made-up queue pair whose SENDs the thread-local fakes above see.
struct RefusalLane {
    device: Box<Device>,
    slab: Vec<u8>,
    scratch: Vec<u8>,
}
impl RefusalLane {
    fn new() -> Self {
        let lane = Self {
            device: Device::new(refusal_post, no_receive, refusal_poll, KEY),
            slab: vec![0xa5_u8; S * D * 2],
            scratch: vec![0_u8; P * D],
        };
        REFUSAL_SLAB.set(lane.slab.as_ptr().addr());
        REFUSAL_SENDS.with(|s| s.borrow_mut().clear());
        lane
    }
    fn context(&mut self) -> ReadContext {
        let (slab, bytes) = (self.slab.as_mut_ptr(), self.slab.len());
        ReadContext {
            queue: self.device.queue(slab, bytes, bytes, S as u32),
            stop: Stop::NONE,
            slab,
            slab_bytes: bytes,
            staging: self.scratch.as_mut_ptr(),
            staging_bytes: self.scratch.len(),
            message_bytes: S as u32,
            depth: D as u32,
            lanes: 0,
            lane: 0,
        }
    }
}
/// An idle lane: a cold refusal only waits for its SENDs.
struct Idle(c_int);
impl Control for Idle {
    fn poll(&mut self) -> Result<Option<Uplink>, c_int> {
        unreachable!("a refusal takes no frame")
    }
    fn live(&self) -> Result<(), c_int> {
        if self.0 == 0 { Ok(()) } else { Err(self.0) }
    }
    fn clock(&self) -> f64 {
        0.
    }
    fn timeout(&self) -> f64 {
        10.
    }
    fn admit(&mut self, _: &Uplink) -> Result<Tx, c_int> {
        unreachable!()
    }
    fn admitted(&self) -> bool {
        unreachable!()
    }
    fn finished(&mut self, _: &Finished<'_>) {
        unreachable!("a refusal is no transaction")
    }
}
#[test]
fn batch_refusal_fills_exactly_the_posted_first_group() {
    for lengths in [
        &[1_u32][..],
        &[4096, P as u32],
        &[P as u32, 17, 1],
        &[P as u32 - 1, 2, 3],
    ] {
        let mut lane = RefusalLane::new();
        let c = lane.context();
        let frames: Vec<_> = lengths
            .iter()
            .enumerate()
            .map(|(i, &n)| (TLShareReadStripeBytes as u64 + 31 * i as u64, n))
            .collect();
        REFUSED.with(|r| r.borrow_mut().clear());
        // SAFETY: the fixture owns both idle banks and synchronous callbacks.
        let result = unsafe { refuse(&c, 77, &frames, libc::EBADF, &Idle(0)) };
        assert_eq!(result, Ok(()));
        // One post of every frame from slot 0, and its completions awaited.
        REFUSED.with(|r| assert_eq!(*r.borrow(), [(0, frames.len() as u32, 0)]));
        let slab = &lane.slab;
        for (i, &(offset, n)) in frames.iter().enumerate() {
            let frame = &slab[i * S..(i + 1) * S];
            let crc = |b: &[u8]| crc(b);
            assert_eq!(
                crate::protocol::refusal(frame, 77, i as u64, offset, n, crc),
                Some(libc::EBADF)
            );
            // The native adapter sends header + payload bytes: zeros, then the
            // untouched rest of the registered slot.
            assert!(frame[H..H + n as usize].iter().all(|b| *b == 0));
            assert!(frame[H + n as usize..].iter().all(|b| *b == 0xa5));
            assert!(crate::protocol::refusal(frame, 77, i as u64 + 1, offset, n, crc).is_none());
        }
        assert!(slab[frames.len() * S..].iter().all(|b| *b == 0xa5));
    }
    // Nothing is sent for a malformed refusal: no frames, more than one group,
    // an empty or oversized frame, or a zero status.
    let mut lane = RefusalLane::new();
    let c = lane.context();
    REFUSED.with(|r| r.borrow_mut().clear());
    for (frames, status) in [
        (&[][..], libc::EIO),
        (&[(0, 1); 4][..], libc::EIO),
        (&[(0, 0)][..], libc::EIO),
        (&[(0, P as u32 + 1)][..], libc::EIO),
        (&[(0, 1)][..], 0),
    ] {
        // SAFETY: rejected before any storage or callback is touched.
        let result = unsafe { refuse(&c, 77, frames, status, &Idle(0)) };
        assert_eq!(
            result.map_err(|(error, stage)| (error, stage.to_str().unwrap())),
            Err((libc::EINVAL, "read_refusal_prepare"))
        );
    }
    REFUSED.with(|r| assert!(r.borrow().is_empty()));
    assert!(lane.slab.iter().all(|b| *b == 0xa5));
    // A refusal whose SENDs never complete ends with the lane.
    STALLED.with(|s| s.set(true));
    // SAFETY: as above; the frames' completions never arrive.
    let result = unsafe { refuse(&c, 77, &[(0, 1)], libc::EIO, &Idle(libc::ECONNRESET)) };
    STALLED.with(|s| s.set(false));
    assert_eq!(
        result.map_err(|(error, stage)| (error, stage.to_str().unwrap())),
        Err((libc::ECONNRESET, "read_refusal_completion"))
    );
}

thread_local! {
    /// The compact posting test's SENDs: (address, length, key, work ID).
    static COMPACT: std::cell::RefCell<Vec<(usize, u32, u32, u64)>> = const {std::cell::RefCell::new(Vec::new())};
}
unsafe extern "C" fn compact_post(
    _: *mut ibv::ibv_qp,
    wr: *mut ibv::ibv_send_wr,
    _: *mut *mut ibv::ibv_send_wr,
) -> c_int {
    // SAFETY: the request the lane posted.
    let (bytes, length, key, id) = unsafe { fake::send_of(wr) };
    COMPACT.with(|c| c.borrow_mut().push((bytes.addr(), length, key, id)));
    0
}
unsafe extern "C" fn no_poll(_: *mut ibv::ibv_cq, _: c_int, _: *mut ibv::ibv_wc) -> c_int {
    unreachable!("posting polls nothing")
}
/// A read posts one unchained, signaled SEND per slot of its frame's header
/// and payload, never the unsent rest of the registered slot, from the
/// slot's own address. A batch whose frames are not all the data or refusal
/// frames of their messages, or that leaves the data banks, posts nothing.
#[test]
fn read_frames_post_their_header_and_payload_only() {
    let mut device = Device::new(compact_post, no_receive, no_poll, KEY);
    let mut slab = vec![0_u8; 2 * D * S + 2 * 4096];
    let (base, bytes) = (slab.as_mut_ptr(), slab.len());
    let c = ReadContext {
        queue: device.queue(base, bytes, 2 * D * S, S as u32),
        stop: Stop::NONE,
        slab: base,
        slab_bytes: bytes,
        staging: ptr::null_mut(),
        staging_bytes: 0,
        message_bytes: S as u32,
        depth: D as u32,
        lanes: 0,
        lane: 0,
    };
    let prepare = |slab: &mut [u8], slot: usize, sequence: u64, length: u32| {
        let frame = &mut slab[slot * S..(slot + 1) * S];
        DataHeader::new(73, sequence, sequence * P as u64, length)
            .sealed(&frame[H..H + length as usize])
            .encode(frame);
    };
    let posted = || COMPACT.with(|c| std::mem::take(&mut *c.borrow_mut()));
    for (index, payload) in [1, 4096, 16384, P as u32].into_iter().enumerate() {
        let sequence = 11 + index as u64;
        prepare(&mut slab, D + 1, sequence, payload);
        let mut lengths = [0; D];
        // SAFETY: a prepared slot of the fixture's slab and device.
        let error = unsafe { post_sends(&c, sequence, 1, D as u32 + 1, &mut lengths) };
        assert_eq!(error, 0);
        assert_eq!(lengths[0], H as u32 + payload);
        let at = slab[(D + 1) * S..].as_ptr().addr();
        assert_eq!(posted(), [(at, H as u32 + payload, KEY, sequence)]);
    }
    // The final short frame follows two whole payloads in the second bank:
    // the lengths shrink, never the registered slot addresses.
    let lengths = [P as u32, P as u32, 17];
    for (index, &length) in lengths.iter().enumerate() {
        prepare(&mut slab, D + index, 31 + index as u64, length);
    }
    // The second bank's whole group, messages 31 to 33.
    // SAFETY: the fixture's slab and device; a refused batch posts nothing.
    let group = |c: &ReadContext| unsafe { post_sends(c, 31, D as u32, D as u32, &mut [0; D]) };
    assert_eq!(group(&c), 0);
    let expected: Vec<_> = (0..D)
        .map(|i| {
            let at = slab[(D + i) * S..].as_ptr().addr();
            (at, H as u32 + lengths[i], KEY, 31 + i as u64)
        })
        .collect();
    assert_eq!(posted(), expected);
    // A malformed final header rejects the whole batch before any post.
    let last = 2 * D - 1;
    let word = |slab: &mut [u8], at: usize, value: u32| {
        slab[last * S + at..last * S + at + 4].copy_from_slice(&value.to_be_bytes())
    };
    for payload in [0, P as u32 + 1] {
        word(&mut slab, 32, payload);
        assert_eq!(group(&c), libc::EPROTO);
    }
    word(&mut slab, 32, 17);
    slab[last * S + 16..last * S + 24].copy_from_slice(&31_u64.to_be_bytes());
    assert_eq!(group(&c), libc::EPROTO);
    slab[last * S + 16..last * S + 24].copy_from_slice(&33_u64.to_be_bytes());
    word(&mut slab, 4, TLShareProtocolVersion as u32 + 1);
    assert_eq!(group(&c), libc::EPROTO);
    word(&mut slab, 4, TLShareProtocolVersion as u32);
    assert!(posted().is_empty());
    // A refusal fills the client's posted receives with the same exact
    // lengths; any other magic is refused.
    word(&mut slab, 0, TLShareRefusalMagic as u32);
    assert_eq!(group(&c), 0);
    assert_eq!(posted(), expected);
    word(&mut slab, 0, protocol::TLShareDownlinkMagic as u32);
    assert_eq!(group(&c), libc::EPROTO);
    word(&mut slab, 0, TLShareDataMagic as u32);
    // No messages, more than a group, or slots past the data banks.
    for (count, slot) in [(0, D), (D + 1, 0), (1, 2 * D), (2, 2 * D - 1)] {
        // SAFETY: rejected before any slot is read.
        let error = unsafe { post_sends(&c, 31, count as u32, slot as u32, &mut [0; D]) };
        assert_eq!(error, libc::EINVAL, "{count} at {slot}");
    }
    assert!(posted().is_empty());
}

#[test]
fn advice_covers_the_physical_ranges_a_pread_reads() {
    let stripe = TLShareReadStripeBytes as u64;
    for lanes in [0, 1] {
        assert_eq!(physical_ranges(5, 7, lanes, 0), Some([(5, 7), (0, 0)]));
    }
    // Lane 3 of 4: within one of its stripes, and across into its next.
    let physical = |logical| physical_offset(logical, 4, 3).unwrap();
    assert_eq!(
        physical_ranges(stripe + 9, 4096, 4, 3),
        Some([(physical(stripe + 9), 4096), (0, 0)])
    );
    assert_eq!(
        physical_ranges(stripe - 11, 4096, 4, 3),
        Some([(physical(stripe - 11), 11), (physical(stripe), 4085)])
    );
    assert_eq!(physical_ranges(i64::MAX as u64, 1, 4, 3), None);
}

#[test]
fn batch_entries_are_advised_ahead_and_none_counts_once_the_lane_is_idle() {
    // The first pread waits until the device holds nine advised entries:
    // the entries past the first group, whose preads start only once it
    // returned, are advised while it waits. None counts on the device once
    // the lane is idle, a successor's, a striped lane's and a failed batch's
    // included. Each case has a device of its own, which no other test's
    // lane takes.
    let cases = [
        (false, false, false),
        (true, false, false),
        (false, true, false),
        (false, false, true),
    ];
    for (case, (striped, successor, failed)) in cases.into_iter().enumerate() {
        let mut f = batch_fixture(12);
        f.advice_device = DEVICE + 1 + case as u64;
        if striped {
            f.lanes = 4;
            f.lane = 3;
        }
        if successor {
            f.lag = 50;
            f.successor(12, 9);
        }
        if failed {
            f.fail_read = 4;
            f.read_error = libc::EIO;
            assert_eq!(f.run(), (libc::EIO, "read_prepare"));
        } else {
            f.await_advice = 9;
            assert_eq!(f.run(), (0, ""));
            // Their descriptors have no file: the kernel took none of it.
            assert_eq!(record(&f, 99).advised, 0);
        }
        assert_eq!(read_advice::device(f.advice_device).held(), 0, "{case}");
    }
}

#[test]
fn read_messages_are_advised_ahead_and_none_counts_once_the_lane_is_idle() {
    // As a batch's entries: the first pread waits until the device holds
    // nine advised messages, which the lane reads only once it returned.
    // None counts on the device once the lane is idle, a striped lane's, a
    // retried pass's and a failed READ's included. Each case has a device of
    // its own, apart from the batch cases'.
    let cases = [
        (false, false, false),
        (true, false, false),
        (false, true, false),
        (false, false, true),
    ];
    for (case, (striped, retried, failed)) in cases.into_iter().enumerate() {
        let mut f = Fixture::new(12);
        f.advice_device = DEVICE + 5 + case as u64;
        if striped {
            f.offset = TLShareReadStripeBytes as u64 - 137;
            f.lanes = 2;
            f.lane = 1;
        }
        if retried {
            f.retry = 7;
        }
        if failed {
            f.fail_read = 4;
            f.read_error = libc::EIO;
            assert_eq!(f.run(), (libc::EIO, "read_prepare"));
        } else {
            f.await_advice = 9;
            assert_eq!(f.run(), (0, ""));
            // Its descriptor has no file: the kernel took none of it.
            assert_eq!(record(&f, 99).advised, 0);
        }
        assert_eq!(read_advice::device(f.advice_device).held(), 0, "{case}");
    }
}

#[test]
fn a_read_advises_each_message_of_its_lane_local_range() {
    // Each message of a striped lane's READ is one entry, at its physical
    // ranges in the file: the kernel takes all four, the first's, which
    // crosses into the lane's next stripe, and the last short one's included.
    // The file ends with the READ's last physical byte, and the kernel
    // refuses advice past the end (EFBIG). The transaction's end releases
    // them; a READ with no device has none.
    let stripe = TLShareReadStripeBytes as u64;
    let (offset, length) = (stripe - P as u64 / 2, 3 * P as u64 + 5);
    let end = physical_offset(offset + length - 1, 2, 1).unwrap() + 1;
    let path = std::env::temp_dir().join(format!(
        "rotorfs-read-advice-messages-{}",
        std::process::id()
    ));
    let mut file = std::fs::File::options()
        .read(true)
        .write(true)
        .create_new(true)
        .open(&path)
        .unwrap();
    std::fs::remove_file(&path).unwrap();
    std::io::Write::write_all(&mut file, &vec![7; end as usize]).unwrap();
    let mut f = Fixture::new(1);
    f.lanes = 2;
    f.lane = 1;
    let c = f.context();
    // SAFETY: both banks are idle and nothing is read.
    let c = unsafe { checked(&c) }.unwrap();
    let device = DEVICE + 9;
    for device in [Some(device), None] {
        let tx = Tx {
            id: 99,
            descriptor: std::os::fd::AsRawFd::as_raw_fd(&file),
            offset,
            length,
            entries: Vec::new(),
            device,
            _fds: Vec::new(),
        };
        let t = Transfer::new(c, tx, 0).ok().unwrap();
        let Some(advice) = t.advice.clone() else {
            assert!(device.is_none());
            continue;
        };
        let deadline = Instant::now() + STUCK;
        while advice.advised() < 4 {
            assert!(Instant::now() < deadline, "the messages were never advised");
            thread::sleep(Duration::from_millis(1));
        }
        assert_eq!(read_advice::device(device.unwrap()).held(), 4);
        drop(t);
        assert_eq!(read_advice::device(device.unwrap()).held(), 0);
        assert_eq!(advice.advised(), 4);
    }
}
