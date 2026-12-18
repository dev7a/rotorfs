//! The two sides of a folder's region against each other: the extension's
//! port (port.rs) on one mapping and the Agent's client channel
//! (agent_client.rs) on the other, the channel attached to a lane (lane.rs)
//! that a wire of ibv_fake.rs joins to a server end.
//!
//! The test plays the extension's engines on its own thread, and on a second
//! one where a call must block: it takes slots from a pool over the region's
//! slab and calls the port as an engine does. A thread of its own turns the
//! Agent's lane, since the channel never wakes it, and here also the
//! scripted server of scripted.rs, which serves the bytes of its made-up
//! file. The tests of the real server end (server/cell_wire_port_tests.rs)
//! start the same lane thread against a server session that runs elsewhere.
//!
//! No wait here is a sleep. The port's calls wait on the region's words, as
//! they do in the product. What the test must see on the lane's side it asks
//! the lane's thread for, which answers between two turns (`Bench::lane`) or
//! once a condition holds after a turn (`Bench::until`), and every such wait
//! is bounded. An idle lane thread naps on its queue of jobs, so that it
//! does not spin while the test's thread works.
//!
//! The port's waits and the Agent's write stall run on the slowed clock
//! (clock_hooks.rs), on which their 10 s last a minute of real time: they
//! are hang guards, which a thread that only runs late does not reach. The
//! thread that makes a bench reads that clock until the bench goes, and so
//! does every thread a test starts to call a port.
//!
//! Every region's name is unlinked as soon as its mappings exist, and when
//! its test lets it go, however the test ends. Each test ends by asserting
//! that nothing leaked (`Bench::end`).
use super::{
    agent_client::{Client, GROUP, POPS, READ_WINDOW, RETRIES, WRITE_WINDOW},
    lane::Lane,
    pool::Pool,
    port::{Answer, Fault, Port, Seat},
    scripted::{Arrived, CHANNEL, KIND_ACK, KIND_DATA, KIND_FINAL, KIND_REQUEST, Server, file},
};
use crate::{
    big_endian::{put_u32, put_u64, u32_at, u64_at},
    cell,
    cells::agent_client::SLOWED,
    clock_hooks, crc,
    ibv::fake::{Device, Fate, Wire},
    protocol::{self, ReadBatchEntry},
    queue,
    region::{self, Descriptor, Region, TLRegionHead, TLRegionSeat, Word},
    response::Response,
    verbs,
};
use std::{
    cell::Cell,
    collections::{BTreeMap, HashMap, HashSet},
    ffi::{CString, c_int},
    mem::offset_of,
    ops::Range,
    ptr, slice,
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicU32, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

const KEY: u32 = 0x77;
const SLOT: usize = protocol::TLShareCellSlotBytes as usize;
const HEADER: usize = protocol::TLShareCellHeaderBytes as usize;
const CELL: usize = protocol::TLShareCellBytes as usize;
pub(crate) const PAYLOAD: u64 = protocol::TLShareCellPayloadBytes as u64;
const RECEIVES: usize = protocol::TLShareCellReceiveDepth as usize;
/// A completion queue's entries, as a lane's geometry sizes them.
const ENTRIES: usize = RECEIVES + 8;
const HEAD: usize = region::TLRegionHeadBytes as usize;
const RESPONSE: usize = region::RESPONSE;
const BATCH: u32 = protocol::TLShareCellOperationBatch;
const READ: u32 = protocol::TLShareCellOperationRead;
const WRITE: u32 = protocol::TLShareCellOperationWrite;
const OPEN: u32 = region::TLRegionOperationOpen;
const FEED: u32 = region::TLRegionOperationFeed;
const CANCEL: u32 = region::TLRegionOperationCancel;
const KIND_CANCEL: u32 = protocol::TLShareCellKindCancel;
pub(crate) const ATTACHED: u32 = region::TLRegionStateAttached;
const LOST: u32 = region::TLRegionStateLost;
const FAILED: u32 = region::TLRegionStateFailed;
const DETACHED: u32 = region::TLRegionStateDetached;
const FAULTED: u32 = region::TLRegionStateFaulted;
const CHECKED: u32 = protocol::TLShareCellPayloadChecked as u32;
const REFUSED: u32 = protocol::TLShareCellRefused as u32;
pub(crate) const RETRY: u32 = libc::EBADMSG as u32;
/// The seat of a write.
pub(crate) const WRITE_SEAT: usize = 2;
/// The cells of a write the Agent has not taken, at most.
pub(crate) const FEED_WINDOW: u64 = region::SEAT_FEED as u64;
/// The slots of the Agent's pool, and of the scripted server's.
const POOL: u16 = 200;
const SERVED: u16 = 512;
/// A second folder's channel on the same link.
const OTHER: u32 = CHANNEL + 2;
/// The turns in a row that move nothing before the lane's thread naps, and
/// how long a nap lasts at most.
const SPINS: u32 = 64;
const NAP: Duration = Duration::from_micros(100);
/// Longer than any test waits for what must happen: a wait that lasts this
/// long failed.
const LONG: Duration = Duration::from_secs(60);

/// A name no other test of this process and no other process uses, which is
/// unlinked when its test lets it go, however the test ends. A run that was
/// killed leaves its names, and a later process may have its ID: such a
/// name goes before a test uses it.
pub(crate) struct Name(pub(crate) CString);
impl Name {
    fn new() -> Self {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let next = NEXT.fetch_add(1, Ordering::Relaxed);
        let name = CString::new(format!("/rfs-b{}-{next}", std::process::id())).unwrap();
        let _ = region::unlink(&name);
        Self(name)
    }
}
impl Drop for Name {
    fn drop(&mut self) {
        let _ = region::unlink(&self.0);
    }
}

/// The Agent's end of the wire: its lane, over a pool of its own slab, and
/// the context its runtime borrows. The fields drop in this order, so the
/// lane lets its channels go and the device leaves the wire before the slab
/// goes.
pub(crate) struct Agent {
    pub(crate) lane: Lane,
    slots: u16,
    context: verbs::Context,
    _queue: Box<queue::Queue>,
    device: Option<Box<Device>>,
    /// The lane's slab: shared memory, as a link's is, which each folder's
    /// port maps for reading, with room for the slots the folders bring.
    slab: crate::slab::Slab,
    /// The regions of the folders on the lane, as the Agent maps them, and
    /// the slots the folders brought the pool.
    regions: Vec<Arc<Region>>,
    brought: usize,
}
/// The slots an Agent's slab has room for beyond its own: those its folders
/// bring, as a mounted folder brings its link an extent (links.rs).
const ROOM: usize = 4 * region::TLRegionSlots as usize;
impl Agent {
    /// A started lane on `device`, over `slots` slots.
    fn new(mut device: Box<Device>, slots: u16) -> Self {
        // Zeros, whose pages are never touched unless a cell uses them.
        let slab = crate::slab::Slab::create(SLOT * (slots as usize + ROOM)).unwrap();
        let (base, bytes) = (slab.base().cast::<u8>(), slab.bytes());
        let mut queue = Box::new(device.queue(base, bytes, 0, CELL as u32));
        let context = verbs::Context {
            native: (&raw mut *queue).cast(),
            send: (&raw mut device.send).cast(),
            receive: (&raw mut device.receive).cast(),
            slab: base,
            data: bytes,
            slab_bytes: bytes,
            slot: SLOT as u32,
            stop: ptr::null(),
            control: ptr::null(),
            fence: &raw const device.fence,
        };
        let pool = Pool::reserved(base, bytes, SLOT, slots).unwrap();
        let mut agent = Self {
            lane: Lane::new(Arc::new(pool)),
            slots,
            context,
            _queue: queue,
            device: Some(device),
            slab,
            regions: Vec::new(),
            brought: 0,
        };
        // SAFETY: the device, its queue and the slab outlive the context,
        // and this thread alone posts and polls them.
        let r = unsafe { verbs::Runtime::direct(&agent.context) };
        assert_eq!(agent.lane.start(&r), Ok(()));
        agent
    }
    /// Retires the lane with `code`, as its link's thread does.
    pub(crate) fn retire(&mut self, code: c_int) -> c_int {
        // SAFETY: as in new().
        let r = unsafe { verbs::Runtime::direct(&self.context) };
        self.lane.retire(&r, code)
    }
    /// The free slots of the lane's pool.
    pub(crate) fn free(&self) -> usize {
        self.lane.pool().free()
    }
    /// A folder comes to the lane: it brings the pool a slot for each of
    /// its region's, as its channel's opening brings its link an extent,
    /// and takes a descriptor of the slab for its port to map.
    fn admit(&mut self, region: &Arc<Region>) -> std::os::fd::OwnedFd {
        assert!(self.lane.pool().grow(region.slots()));
        self.brought += region.slots() as usize;
        self.regions.push(Arc::clone(region));
        self.slab.descriptor().try_clone_to_owned().unwrap()
    }
    /// The slots of the slab that the lane's folders hold: one for each
    /// cell handed over under a slot of a folder's region.
    fn held(&self) -> usize {
        self.regions
            .iter()
            .map(|region| {
                (0..region.slots())
                    .filter(|&slot| region.handed(slot).is_some())
                    .count()
            })
            .sum()
    }
    /// The slots the pool has, with those its folders brought.
    fn all(&self) -> usize {
        self.slots as usize + self.brought
    }
    /// Lets the queue pair go and takes back every slot the link held,
    /// and those its folders held: how many slots of the pool are then not
    /// free.
    fn release(&mut self) -> usize {
        drop(self.device.take());
        // SAFETY: the queue pair's device is gone.
        unsafe { self.lane.release() };
        self.all() - self.free()
    }
}

/// A write as the scripted server took it.
pub(crate) struct Written {
    request: cell::Request,
    /// The cell it expects next, and where its window ends.
    next: u64,
    end: u64,
    /// The payload of each cell it took, by sequence: the latest one.
    pub(crate) cells: BTreeMap<u64, Vec<u8>>,
}
/// What the scripted server does with the cells that land: a share server's
/// part of the operations, as far as a client sees it. Its file is the
/// made-up one of scripted.rs.
#[derive(Default)]
pub(crate) struct Model {
    /// Every REQUEST and ACK that landed, in order: (channel, kind,
    /// request, sequence, status).
    control: Vec<(u32, u32, u64, u64, u32)>,
    /// Every DATA cell that landed, in order: (channel, request, sequence).
    data: Vec<(u32, u64, u64)>,
    reads: HashMap<(u32, u64), cell::Request>,
    writes: HashMap<(u32, u64), Written>,
    /// The writes whose last cell landed.
    pub(crate) written: HashMap<(u32, u64), Written>,
    /// The ACKs the server sent for writes, in order: (request, next,
    /// status).
    answered: Vec<(u64, u64, c_int)>,
    /// The requests the server refuses, each with its errno.
    refuse: HashMap<u64, c_int>,
    /// The requests the server takes and never answers.
    mute: HashSet<u64>,
    /// The reads whose passes wait for `release` from this cell on.
    hold: HashMap<u64, u64>,
    /// The passes that wait: the read, and the pass's first cell.
    held: Vec<((u32, u64), u64)>,
    /// The windows of a write the server asks for again, oldest first: the
    /// write, the window's end, and the cell to send again from.
    again: Vec<(u64, u64, u64)>,
    /// The writes the server ends early: the cells it takes first, its
    /// FINAL's status and the bytes its response names.
    early: HashMap<u64, (u64, c_int, u64)>,
    /// The writes the server ends with ENOSPC right behind its first retry
    /// ACK, before any cell of the pass it asked for.
    faint: HashSet<u64>,
    /// The requests whose CANCEL landed, and the cells of them that landed
    /// behind it.
    cancelled: HashSet<(u32, u64)>,
    late: u64,
}
impl Model {
    /// Sends the pass of read `key` from cell `from`, up to any hold point
    /// recorded for `key.1`, keeping the rest for `release`.
    fn pass(&mut self, server: &mut Server, key: (u32, u64), from: u64) {
        let request = self.reads[&key];
        let total = cells(&request);
        let end = if request.operation == READ {
            (from + READ_WINDOW).min(total)
        } else {
            total
        };
        let limit = self.hold.get(&key.1).copied().unwrap_or(u64::MAX);
        let send_end = end.min(limit);
        for sequence in from..send_end {
            let (offset, bytes) = expects(&request, sequence).unwrap();
            let payload = file(offset, bytes as usize);
            let header = cell::Header::data(
                key.0,
                key.1,
                sequence,
                offset,
                &payload,
                true,
                crc::checksum,
            );
            server.queue(header, &payload);
        }
        if send_end < end {
            self.held.push((key, send_end));
        }
    }
    /// Sends the passes of read `id` that waited, and holds no more of it.
    fn release(&mut self, server: &mut Server, id: u64) {
        self.hold.remove(&id);
        for (key, from) in std::mem::take(&mut self.held) {
            if key.1 == id {
                self.pass(server, key, from);
            } else {
                self.held.push((key, from));
            }
        }
    }
    fn serve(&mut self, server: &mut Server, landed: &[Arrived]) {
        for (header, payload) in landed {
            assert!(header.intact(payload, crc::checksum));
            let (channel, id) = (header.channel, header.request);
            let key = (channel, id);
            if header.kind != KIND_DATA {
                self.control
                    .push((channel, header.kind, id, header.sequence, header.status));
            }
            self.late += u64::from(self.cancelled.contains(&key));
            match header.kind {
                KIND_REQUEST => {
                    let request = cell::request(payload).expect("a REQUEST's record");
                    if self.mute.contains(&id) {
                        continue;
                    }
                    if let Some(errno) = self.refuse.remove(&id) {
                        last(server, channel, id, errno, true, None);
                    } else if request.operation == WRITE {
                        let total = cells(&request);
                        let written = Written {
                            request,
                            next: 0,
                            end: total.min(1 + WRITE_WINDOW),
                            cells: BTreeMap::new(),
                        };
                        self.writes.insert(key, written);
                    } else {
                        self.reads.insert(key, request);
                        self.pass(server, key, 0);
                    }
                }
                KIND_ACK => {
                    let request = *self.reads.get(&key).expect("an ACK for an open read");
                    if header.status == 0 && header.sequence == cells(&request) {
                        self.reads.remove(&key);
                    } else {
                        self.pass(server, key, header.sequence);
                    }
                }
                KIND_DATA => {
                    self.data.push((channel, id, header.sequence));
                    // The server drops the DATA of a write it does not have
                    // open.
                    let Some(write) = self.writes.get_mut(&key) else {
                        continue;
                    };
                    let request = write.request;
                    let total = cells(&request);
                    assert_eq!(header.sequence, write.next, "a write's cell out of order");
                    let place =
                        cell::write_cell(request.count as usize, request.length, header.sequence);
                    assert_eq!(place, Some((header.offset, header.payload)));
                    assert!(
                        header.sequence != 0 || header.flags & CHECKED != 0,
                        "a table that is not checked"
                    );
                    write.cells.insert(header.sequence, payload.clone());
                    write.next += 1;
                    if let Some(&(_, status, bytes)) = self
                        .early
                        .get(&id)
                        .filter(|&&(after, ..)| after == write.next)
                    {
                        let record = response(id, status, request.handle, bytes);
                        last(server, channel, id, status, false, Some(&record));
                        self.early.remove(&id);
                        self.writes.remove(&key);
                        continue;
                    }
                    if write.next != write.end {
                        continue;
                    }
                    let again = self
                        .again
                        .first()
                        .is_some_and(|&(of, end, _)| of == id && end == write.end);
                    if again {
                        let (_, _, from) = self.again.remove(0);
                        ack(server, channel, id, from, libc::EBADMSG);
                        self.answered.push((id, from, libc::EBADMSG));
                        write.next = from;
                        if self.faint.remove(&id) {
                            let record = response(id, libc::ENOSPC, request.handle, 0);
                            last(server, channel, id, libc::ENOSPC, false, Some(&record));
                            self.writes.remove(&key);
                        }
                    } else if write.end < total {
                        ack(server, channel, id, write.end, 0);
                        self.answered.push((id, write.end, 0));
                        write.end = (write.end + WRITE_WINDOW).min(total);
                    } else {
                        let record = response(id, 0, request.handle, request.length);
                        last(server, channel, id, 0, false, Some(&record));
                        let write = self.writes.remove(&key).unwrap();
                        self.written.insert(key, write);
                    }
                }
                KIND_CANCEL => {
                    self.cancelled.insert(key);
                    // An open request ends with one FINAL, behind no cell
                    // of it: what waited of it is dropped, a pass kept for
                    // `release` among it. A request that ended by itself
                    // crossed its CANCEL.
                    let open = self.reads.remove(&key).is_some()
                        | self.writes.remove(&key).is_some()
                        | self.mute.remove(&id);
                    if open {
                        self.hold.remove(&id);
                        self.held.retain(|&(of, _)| of != key);
                        server.drop_data(channel, id);
                        last(server, channel, id, libc::ECANCELED, false, None);
                    }
                }
                _ => panic!("a FINAL from a client"),
            }
        }
    }
    /// Whether the CANCEL of `channel`'s request `id` landed.
    fn cancelled(&self, channel: u32, id: u64) -> bool {
        self.cancelled.contains(&(channel, id))
    }
    /// The ACKs of `id` that landed: (next, status).
    fn acks(&self, id: u64) -> Vec<(u64, u32)> {
        self.control
            .iter()
            .filter(|cell| cell.1 == KIND_ACK && cell.2 == id)
            .map(|cell| (cell.3, cell.4))
            .collect()
    }
    /// Whether the REQUEST of `channel`'s request `id` landed.
    fn asked(&self, channel: u32, id: u64) -> bool {
        self.control
            .iter()
            .any(|cell| (cell.0, cell.1, cell.2) == (channel, KIND_REQUEST, id))
    }
    /// The sequences of the DATA cells of write `id` that landed, in order.
    fn sequences(&self, id: u64) -> Vec<u64> {
        let of = self.data.iter().filter(|cell| cell.1 == id);
        of.map(|cell| cell.2).collect()
    }
}
fn ack(server: &mut Server, channel: u32, id: u64, next: u64, status: c_int) {
    let header = cell::Header {
        kind: KIND_ACK,
        channel,
        request: id,
        sequence: next,
        status: status as u32,
        ..cell::Header::default()
    };
    server.queue(header, &[]);
}
/// Queues a FINAL: a refusal when `refused`, with a write's response.
fn last(
    server: &mut Server,
    channel: u32,
    id: u64,
    status: c_int,
    refused: bool,
    response: Option<&[u8; RESPONSE]>,
) {
    let payload = response.map_or(&[][..], |response| &response[..]);
    let mut header = cell::Header::data(channel, id, 0, 0, payload, false, crc::checksum);
    header.kind = KIND_FINAL;
    header.status = status as u32;
    if refused {
        header.flags |= REFUSED;
    }
    server.queue(header, payload);
}
/// A write's response record, as the scripted server seals it.
fn response(id: u64, status: c_int, handle: u64, transferred: u64) -> [u8; RESPONSE] {
    let mut response = [0; RESPONSE];
    put_u32(&mut response, 0, protocol::TLShareResponseMagic as u32);
    put_u32(&mut response, 4, protocol::TLShareProtocolVersion as u32);
    put_u32(&mut response, 8, status as u32);
    put_u32(&mut response, 12, protocol::TLShareItemTypeFile as u32);
    put_u64(&mut response, 16, id);
    put_u64(&mut response, 24, handle);
    put_u64(&mut response, 32, 9);
    put_u64(&mut response, 40, transferred);
    put_u64(&mut response, 56, 8192);
    response
}

/// What the lane's thread owns: the Agent's lane and, on the wire's other
/// end, the scripted server with what it does. The Agent drops first, then
/// the server.
pub(crate) struct Stage {
    pub(crate) agent: Agent,
    /// None when the wire's other end runs elsewhere.
    peer: Option<Server>,
    pub(crate) model: Model,
    /// The conditions the test waits for, each with where to say it holds.
    waiting: Vec<(Check, mpsc::Sender<()>)>,
}
type Job = Box<dyn FnOnce(&mut Stage) + Send>;
type Check = Box<dyn FnMut(&mut Stage) -> bool + Send>;
impl Stage {
    /// One turn of the Agent's lane, then one of the scripted server, which
    /// answers what landed: whether anything moved.
    fn step(&mut self) -> bool {
        let mut moved = false;
        if self.agent.lane.retired().is_none() {
            // SAFETY: as in Agent::new().
            let r = unsafe { verbs::Runtime::direct(&self.agent.context) };
            if let Ok(turn) = self.agent.lane.turn(&r) {
                moved = turn.landed != 0 || turn.completed != 0;
            }
        }
        if let Some(server) = self.peer.as_mut() {
            let cells = server.turn();
            moved |= !cells.is_empty();
            self.model.serve(server, &cells);
        }
        moved
    }
    /// Answers the waits whose condition holds.
    fn check(&mut self) {
        let mut waiting = std::mem::take(&mut self.waiting);
        waiting.retain_mut(|(check, done)| {
            let holds = check(self);
            if holds {
                let _ = done.send(());
            }
            !holds
        });
        waiting.append(&mut self.waiting);
        self.waiting = waiting;
    }
    /// Sends the passes of read `id` that the scripted server kept.
    fn release(&mut self, id: u64) {
        let server = self.peer.as_mut().expect("a scripted server");
        self.model.release(server, id);
    }
}

/// One link as a test holds it: the wire, and the thread that turns the
/// Agent's lane on one of its ends. The thread that makes it reads the
/// slowed clock until it goes.
pub(crate) struct Bench {
    pub(crate) wire: Arc<Wire>,
    jobs: Option<mpsc::Sender<Job>>,
    thread: Option<thread::JoinHandle<()>>,
    /// The name of every region a folder of this link had.
    names: Mutex<Vec<CString>>,
    _clock: clock_hooks::Armed,
}
impl Bench {
    /// A link whose other end is the scripted server.
    fn new() -> Self {
        Self::over(POOL)
    }
    /// A link whose other end is the scripted server, and whose Agent has
    /// a pool of `pool` slots.
    fn over(pool: u16) -> Self {
        let (wire, [first, second]) = Wire::pair(KEY, ENTRIES);
        Self::start(wire, first, pool, Some(second), |_| {})
    }
    /// A link whose other end runs elsewhere. The lane's thread calls
    /// `prepare` on its device before the lane starts.
    pub(crate) fn beside(
        wire: Arc<Wire>,
        device: Box<Device>,
        prepare: impl FnOnce(&mut Device) + Send + 'static,
    ) -> Self {
        Self::start(wire, device, POOL, None, prepare)
    }
    /// A link whose Agent's end is `device`, over a pool of `pool` slots.
    /// With `peer` the lane's thread also turns a scripted server on it.
    fn start(
        wire: Arc<Wire>,
        device: Box<Device>,
        pool: u16,
        peer: Option<Box<Device>>,
        prepare: impl FnOnce(&mut Device) + Send + 'static,
    ) -> Self {
        let (jobs, queue) = mpsc::channel::<Job>();
        let turn = move || {
            let mut device = device;
            prepare(&mut device);
            let mut stage = Stage {
                agent: Agent::new(device, pool),
                peer: peer.map(|device| Server::new(device, SERVED)),
                model: Model::default(),
                waiting: Vec::new(),
            };
            let mut idle = 0;
            loop {
                // A thread with nothing to turn waits for the test's next
                // job, for a nap at most: a port may have pushed meanwhile.
                let job = if idle < SPINS {
                    queue
                        .try_recv()
                        .map_err(|error| error == mpsc::TryRecvError::Disconnected)
                } else {
                    queue
                        .recv_timeout(NAP)
                        .map_err(|error| error == mpsc::RecvTimeoutError::Disconnected)
                };
                match job {
                    Ok(job) => {
                        job(&mut stage);
                        idle = 0;
                    }
                    Err(true) => break,
                    Err(false) => {}
                }
                idle = if stage.step() { 0 } else { idle + 1 };
                stage.check();
            }
        };
        let thread = thread::Builder::new().name("lane".into()).spawn(turn);
        Self {
            wire,
            jobs: Some(jobs),
            thread: Some(thread.unwrap()),
            names: Mutex::new(Vec::new()),
            _clock: clock_hooks::slowed(),
        }
    }
    fn send(&self, job: Job) {
        let jobs = self.jobs.as_ref().expect("a running lane");
        jobs.send(job).expect("the lane's thread ended");
    }
    /// Runs `job` on the lane's thread, between two turns: what it returns.
    pub(crate) fn lane<R: Send + 'static>(
        &self,
        job: impl FnOnce(&mut Stage) -> R + Send + 'static,
    ) -> R {
        let (done, result) = mpsc::channel();
        self.send(Box::new(move |stage| {
            let _ = done.send(job(stage));
        }));
        result
            .recv_timeout(LONG)
            .expect("the lane's thread did not answer")
    }
    /// Returns once `check` holds on the lane's thread, which asks it after
    /// each turn.
    pub(crate) fn until(&self, what: &str, check: impl FnMut(&mut Stage) -> bool + Send + 'static) {
        let (done, holds) = mpsc::channel();
        self.send(Box::new(move |stage| {
            stage.waiting.push((Box::new(check), done));
        }));
        assert!(
            holds.recv_timeout(LONG).is_ok(),
            "{what} did not happen in {LONG:?}"
        );
    }
    /// A folder with a slab of `slots` slots, its channel `channel` open on
    /// the Agent's lane, its region's name unlinked.
    pub(crate) fn folder(&self, channel: u32, slots: u16) -> Folder {
        self.folder_named(channel, slots).0
    }
    /// A folder, and its region's name, which stays until the caller drops
    /// it: a process that follows no rule can map the region too.
    fn folder_named(&self, channel: u32, slots: u16) -> (Folder, Name) {
        let name = Name::new();
        self.names.lock().unwrap().push(name.0.clone());
        let agent = Arc::new(Region::create(&name.0, slots, SLOT).unwrap());
        let mut port = Port::map(&name.0, agent.bytes()).unwrap();
        let watch = Region::open(&name.0, agent.bytes()).unwrap();
        let pool = Pool::new(port.slab(), slots as usize * SLOT, SLOT, slots).unwrap();
        let client = Client::timed(Arc::clone(&agent), channel, SLOWED, None).unwrap();
        let slab = self.lane(move |stage| {
            let slab = stage.agent.admit(&agent);
            assert_eq!(stage.agent.lane.attach(channel, Box::new(client)), Ok(()));
            if let Some(server) = stage.peer.as_mut().filter(|_| channel != CHANNEL) {
                server.carried.push(channel);
            }
            slab
        });
        // The bench keeps the Agent's end of the pipe: nothing here takes a
        // folder's slots back.
        let (let_go, held) = crate::link_client::pipe().unwrap();
        port.take_slab(slab, held).unwrap();
        let folder = Folder {
            port,
            pool,
            watch,
            channel,
            slots,
            _let_go: let_go,
        };
        assert_eq!(
            (folder.port.state(), folder.port.channel()),
            (ATTACHED, channel)
        );
        (folder, name)
    }
    /// The ACKs of `id` that landed at the scripted server, once the link
    /// is quiet: a read's closing ACK leaves after the port saw its end.
    fn acks(&self, id: u64) -> Vec<(u64, u32)> {
        self.settle();
        self.lane(move |stage| stage.model.acks(id))
    }
    /// Queues a stop of the lane's thread between two turns, which lasts
    /// until the sender is dropped: the sender, and where the thread says
    /// that it stopped. A stop that lasts LONG fails the lane's thread.
    fn stop_next(&self) -> (mpsc::Sender<()>, mpsc::Receiver<()>) {
        let (gate, open) = mpsc::channel::<()>();
        let (stopped, there) = mpsc::channel();
        self.send(Box::new(move |_| {
            let _ = stopped.send(());
            let held = open.recv_timeout(LONG);
            assert!(
                held != Err(mpsc::RecvTimeoutError::Timeout),
                "the lane's thread stayed stopped for {LONG:?}"
            );
        }));
        (gate, there)
    }
    /// Stops the lane's thread between two turns until the sender it
    /// returns is dropped, as a lane thread that runs late.
    fn stall(&self) -> mpsc::Sender<()> {
        let (gate, there) = self.stop_next();
        let stopped = there.recv_timeout(LONG);
        stopped.expect("the lane's thread did not stop");
        gate
    }
    /// Lets a stopped lane thread make one turn and stops it again.
    fn turn_once(&self, gate: mpsc::Sender<()>) -> mpsc::Sender<()> {
        let (next, there) = self.stop_next();
        drop(gate);
        let stopped = there.recv_timeout(LONG);
        stopped.expect("the lane's thread did not stop");
        next
    }
    /// Returns once nothing is on its way on the link, and asserts that the
    /// Agent's lane then holds only its receives' slots, beside those its
    /// folders hold.
    pub(crate) fn settle(&self) {
        let wire = Arc::clone(&self.wire);
        let mut quiet = 0;
        self.until("the link going quiet", move |stage| {
            let lane = &stage.agent.lane;
            let busy = lane.in_flight() != 0 || lane.unsent() != 0 || wire.posted(1).0 != 0;
            quiet = if busy { 0 } else { quiet + 1 };
            quiet == 3
        });
        let (out, all) = self.lane(|stage| {
            let agent = &stage.agent;
            (agent.free() + agent.held(), agent.all())
        });
        assert_eq!(out, all - RECEIVES);
    }
    /// Ends the test: nothing leaked. The lane's link is quiet and holds
    /// only its receives' slots, unless it retired. Every slot of each of
    /// `folders`' pools is free. No region's name is left. Once the queue
    /// pair is gone, every slot of the Agent's pool is free.
    pub(crate) fn end(mut self, folders: &[&Folder]) {
        if self.lane(|stage| stage.agent.lane.retired()).is_none() {
            self.settle();
        }
        for folder in folders {
            assert_eq!(
                folder.pool.free(),
                folder.slots as usize,
                "a slot of channel {:#x}'s slab is not back",
                folder.channel
            );
        }
        for name in self.names.lock().unwrap().iter() {
            assert_eq!(region::unlink(name), Err(libc::ENOENT), "{name:?} is left");
        }
        assert_eq!(self.lane(|stage| stage.agent.release()), 0);
        self.stop();
    }
    /// Ends the lane's thread and passes on what it failed with.
    fn stop(&mut self) {
        drop(self.jobs.take());
        if let Some(thread) = self.thread.take()
            && let Err(panic) = thread.join()
            && !thread::panicking()
        {
            std::panic::resume_unwind(panic);
        }
    }
}
impl Drop for Bench {
    fn drop(&mut self) {
        self.stop();
    }
}

/// One folder as its extension holds it: the port, and the pool the
/// extension keeps over the region's slab.
pub(crate) struct Folder {
    pub(crate) port: Port,
    pub(crate) pool: Pool,
    /// A mapping of the region that no port holds, to look at the words the
    /// Agent stores.
    pub(crate) watch: Region,
    pub(crate) channel: u32,
    pub(crate) slots: u16,
    /// The Agent's end of the pipe whose other end the port keeps.
    _let_go: std::os::fd::OwnedFd,
}
impl Folder {
    /// Takes `count` slots from the extension's pool.
    pub(crate) fn take(&self, count: usize) -> Vec<u16> {
        let mut slots = vec![0; count];
        assert!(self.pool.take(&mut slots), "the folder's pool has slots");
        slots
    }
    /// The cell handed over under `slot`, where the port reads it: its
    /// header and its payload.
    fn cell(&self, slot: u16) -> (cell::Header, Vec<u8>) {
        let at = self.port.cell(slot).expect("a cell handed over");
        // SAFETY: a cell of the link's slab that the port said is ready,
        // which nothing writes while the folder holds its slot.
        let bytes = unsafe { slice::from_raw_parts(at, CELL) };
        let header = cell::Header::decode(bytes, crc::checksum).expect("a cell's header");
        (
            header,
            bytes[HEADER..HEADER + header.payload as usize].to_vec(),
        )
    }
    /// Writes `payload` into `slot` after the room of a cell's header, as
    /// an engine prepares a write's cell.
    pub(crate) fn put(&self, slot: u16, payload: &[u8]) {
        assert!(payload.len() <= CELL - HEADER);
        // SAFETY: within a slot of the live slab that the test took from
        // the pool; a raw copy.
        unsafe {
            ptr::copy_nonoverlapping(
                payload.as_ptr(),
                self.pool.at(slot).add(HEADER),
                payload.len(),
            )
        };
    }
    /// Asserts that the slots hold cells `range` of read `id`, each the
    /// cell its sequence names with `content`'s bytes.
    fn holds(
        &self,
        id: u64,
        request: &cell::Request,
        slots: &[u16],
        range: Range<u32>,
        content: Content<'_>,
    ) {
        for sequence in range {
            let (offset, bytes) = expects(request, u64::from(sequence)).unwrap();
            let (header, payload) = self.cell(slots[sequence as usize]);
            assert_eq!(
                (header.kind, header.channel, header.request),
                (KIND_DATA, self.channel, id)
            );
            assert_eq!(
                (header.sequence, header.offset, header.payload),
                (u64::from(sequence), offset, bytes)
            );
            assert!(
                payload == content(offset, bytes as usize),
                "cell {sequence} of read {id} holds other bytes"
            );
        }
    }
    /// One of the Agent's counts of the write the seat serves.
    fn word(&self, word: Word) -> u64 {
        u64::from(self.watch.get(WRITE_SEAT, word))
    }
    /// The 32-bit word `at` bytes into the region's head.
    fn head(&self, at: usize) -> &AtomicU32 {
        assert!(at.is_multiple_of(4) && at + 4 <= HEAD);
        // SAFETY: an aligned word of the head, which starts HEAD before the
        // slab, in a mapping that lives as long as the region.
        unsafe { &*self.watch.slab().sub(HEAD).add(at).cast::<AtomicU32>() }
    }
    /// The count of the descriptors the folder's port pushed.
    fn pushed(&self) -> u32 {
        self.head(offset_of!(TLRegionHead, tail))
            .load(Ordering::Acquire)
    }
    /// The descriptors in the ring that the Agent has not taken.
    fn waiting(&self) -> u32 {
        let taken = self.head(offset_of!(TLRegionHead, head));
        self.pushed().wrapping_sub(taken.load(Ordering::Acquire))
    }
    /// Returns once a thread sleeps on `seat`: its call found nothing to
    /// return with and waits for the Agent.
    fn asleep(&self, seat: usize) {
        let at = offset_of!(TLRegionHead, seats)
            + seat * size_of::<TLRegionSeat>()
            + offset_of!(TLRegionSeat, sleeping);
        let sleeping = self.head(at);
        let start = Instant::now();
        // The port wakes no one when it sleeps: a look every nap.
        while sleeping.load(Ordering::SeqCst) == 0 {
            assert!(start.elapsed() < LONG, "no thread slept on seat {seat}");
            thread::sleep(NAP);
        }
    }
}

/// A count that one thread of the test moves on and another waits for.
#[derive(Default)]
struct Count {
    value: Mutex<u64>,
    moved: Condvar,
}
impl Count {
    fn set(&self, value: u64) {
        *self.value.lock().unwrap() = value;
        self.moved.notify_all();
    }
    /// Returns once the count holds `value`.
    fn reaches(&self, value: u64, what: &str) {
        let held = self.value.lock().unwrap();
        let waited = self
            .moved
            .wait_timeout_while(held, LONG, |held| *held != value);
        let (held, _) = waited.unwrap();
        assert_eq!(*held, value, "{what} did not happen in {LONG:?}");
    }
}

/// The bytes a file holds: `length` of them from an offset.
pub(crate) type Content<'a> = &'a (dyn Fn(u64, usize) -> Vec<u8> + Sync);
/// A caller that is alive.
fn live() -> c_int {
    0
}

thread_local! {
    /// This thread's fake monotonic clock, in seconds, while it is armed.
    static NOW: Cell<f64> = const { Cell::new(0.) };
}
fn now() -> f64 {
    NOW.get()
}
/// Runs `call`, a wait of a port, so that the wait passes its deadline and
/// the port gives its request up. This thread's monotonic clock stands
/// still for the call, at the time it read before, and the caller's
/// liveness, the first time the wait asks for it, moves the clock on by a
/// wait's deadline: the wait passes its deadline at its next slice. The
/// wait for the Agent's answer to the CANCEL starts behind that and never
/// passes its own, so it lasts until the Agent, on its own thread and
/// clock, answers.
pub(crate) fn lapsing<R>(call: impl FnOnce(&dyn Fn() -> c_int) -> R) -> R {
    NOW.set(queue::monotonic());
    let _clock = clock_hooks::arm(now, None);
    let moved = Cell::new(false);
    call(&|| {
        if !moved.replace(true) {
            NOW.set(NOW.get() + verbs::TIMEOUT);
        }
        0
    })
}

pub(crate) fn batch(entries: &[(u64, u64, u32)]) -> cell::Request {
    let mut request = cell::Request {
        operation: BATCH,
        count: entries.len() as u32,
        ..Default::default()
    };
    for (place, &(handle, offset, length)) in request.entries.iter_mut().zip(entries) {
        *place = ReadBatchEntry {
            handle,
            offset,
            length,
        };
    }
    request
}
pub(crate) fn read(handle: u64, offset: u64, length: u64) -> cell::Request {
    cell::Request {
        operation: READ,
        handle,
        offset,
        length,
        ..Default::default()
    }
}
pub(crate) fn write(handle: u64, count: u32, length: u64) -> cell::Request {
    cell::Request {
        operation: WRITE,
        count,
        handle,
        length,
        ..Default::default()
    }
}
/// The DATA cells of a request: a read's, or a write's with its table.
pub(crate) fn cells(request: &cell::Request) -> u64 {
    match request.operation {
        BATCH => request
            .entries()
            .iter()
            .map(|entry| cell::cells(u64::from(entry.length)))
            .sum(),
        READ => cell::cells(request.length),
        _ => 1 + cell::cells(request.length),
    }
}
/// What DATA cell `sequence` of a read carries.
fn expects(request: &cell::Request, sequence: u64) -> Option<(u64, u32)> {
    if request.operation == BATCH {
        cell::batch_cell(request.entries(), sequence).map(|(_, offset, bytes)| (offset, bytes))
    } else {
        cell::read_cell(request.offset, request.length, sequence)
    }
}

/// An open read as an engine holds it: its seat and the slots it listed.
pub(crate) struct Reading {
    seat: Seat,
    request: cell::Request,
    slots: Vec<u16>,
    /// The cells the port said are ready, which the engine checked.
    ready: u32,
}
impl Reading {
    /// Opens read `request` as request `id`, with slots from the folder's
    /// pool.
    pub(crate) fn open(folder: &Folder, id: u64, request: &cell::Request) -> Self {
        let slots = folder.take(cells(request) as usize);
        let seat = folder.port.open(id, request, &slots, &live);
        Self {
            seat: seat.expect("the read opens"),
            request: *request,
            slots,
            ready: 0,
        }
    }
    fn total(&self) -> u32 {
        self.slots.len() as u32
    }
    /// Waits until at least `until` cells are ready and checks each cell
    /// that became ready against `content`, at once: what the port reports
    /// ready is verified and in its slot then, whatever the Agent still
    /// does. The count the port returned.
    pub(crate) fn wait(
        &mut self,
        folder: &Folder,
        until: u32,
        content: Content<'_>,
    ) -> Result<u32, Fault> {
        let ready = folder.port.wait(self.seat, until, &live)?;
        assert!(
            ready >= until.max(self.ready) && ready <= self.total(),
            "{ready} cells ready after {}, waiting for {until}",
            self.ready
        );
        let id = self.seat.id();
        folder.holds(id, &self.request, &self.slots, self.ready..ready, content);
        self.ready = ready;
        Ok(ready)
    }
    /// Follows the read to its end, a step of `ready` at a time: each count
    /// the port returned, in order.
    pub(crate) fn follow(
        &mut self,
        folder: &Folder,
        content: Content<'_>,
    ) -> Result<Vec<u32>, Fault> {
        let mut seen = Vec::new();
        while self.ready < self.total() {
            let before = self.ready;
            let ready = self.wait(folder, before + 1, content)?;
            assert!(ready > before);
            seen.push(ready);
        }
        Ok(seen)
    }
    /// Ends the read, whose every cell the engine checked, and gives its
    /// slots back to the folder's pool. The Agent counts the last cell
    /// ready before it ends the request, and the seat is free at the end:
    /// `Port::end` waits for it and closes the read.
    pub(crate) fn close(self, folder: &Folder) {
        assert_eq!(self.ready, self.total());
        assert_eq!(folder.port.end(self.seat, &live), Ok(()), "the read ends");
        folder.pool.give(&self.slots);
    }
    /// Waits for the read's cells with no look at them on the way, ends
    /// the read at once, and only then checks every cell against
    /// `content`: the cells stay in their slots, which are the caller's
    /// again.
    fn end(self, folder: &Folder, content: Content<'_>) {
        let total = self.total();
        assert_eq!(folder.port.wait(self.seat, total, &live), Ok(total));
        assert_eq!(folder.port.end(self.seat, &live), Ok(()), "the read ends");
        let id = self.seat.id();
        folder.holds(id, &self.request, &self.slots, 0..total, content);
        folder.pool.give(&self.slots);
    }
    /// Gives the slots of a read that was refused or failed back to the
    /// folder's pool: they are the caller's again.
    pub(crate) fn abandon(self, folder: &Folder) {
        folder.pool.give(&self.slots);
    }
    /// Waits for `until` cells, which never come, past the wait's
    /// deadline: what the port returns once it gave the read up. The slots
    /// of the cells that were not ready hold what they held, whatever
    /// lands for the read from here on.
    pub(crate) fn lapse(&mut self, folder: &Folder, until: u32) -> Result<u32, Fault> {
        lapsing(|live| folder.port.wait(self.seat, until, live))
    }
    /// A copy of each slot of the cells from `first` on, as they are now.
    pub(crate) fn snapshot(&self, folder: &Folder, first: u32) -> Vec<Vec<u8>> {
        let slots = &self.slots[first as usize..];
        // SAFETY: slots of the live slab that the read listed.
        let copy = |&slot| unsafe { slice::from_raw_parts(folder.pool.at(slot), CELL) }.to_vec();
        slots.iter().map(copy).collect()
    }
}
/// Reads `request` through the folder's port as request `id`, checks every
/// cell against `content` as it becomes ready, and closes the read: each
/// count the port returned.
pub(crate) fn fetch(
    folder: &Folder,
    id: u64,
    request: &cell::Request,
    content: Content<'_>,
) -> Result<Vec<u32>, Fault> {
    let mut reading = Reading::open(folder, id, request);
    let seen = reading.follow(folder, content);
    match seen {
        Ok(_) => reading.close(folder),
        Err(_) => reading.abandon(folder),
    }
    seen
}

/// How a write through the port went.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Wrote {
    /// The FINAL's status, whether it is a refusal, and its response.
    pub(crate) status: u32,
    pub(crate) refused: bool,
    pub(crate) response: Option<[u8; RESPONSE]>,
    /// The cell each retry went on from, in order.
    pub(crate) rewinds: Vec<u64>,
    /// The cells the port dropped because an answer waited.
    pub(crate) dropped: u64,
}
/// Writes `request` through the folder's port as request `id`, as an engine
/// does: it prepares each cell in a slot of the folder's pool, `payload`'s
/// bytes for the cell's sequence after the room of a header, and feeds it;
/// on a retry it prepares the cells again from the cell named. `fed` hears
/// of each cell the port queued, with the count of cells fed in the pass.
///
/// After each cell fed it asserts what the two sides keep between them: the
/// port holds a window of slots at most, and the Agent's `taken` is never
/// past the cells fed nor a window behind them.
pub(crate) fn store(
    folder: &Folder,
    id: u64,
    request: &cell::Request,
    payload: &dyn Fn(u64) -> Vec<u8>,
    fed: &dyn Fn(u64),
) -> Result<Wrote, c_int> {
    let Folder { port, pool, .. } = folder;
    let total = cells(request);
    let seat = port.open_write(id, request, &live)?;
    let mut wrote = Wrote {
        status: 0,
        refused: false,
        response: None,
        rewinds: Vec::new(),
        dropped: 0,
    };
    let mut sequence = 0;
    // The Agent's `taken` as the engine last saw it in this pass.
    let mut taken = 0;
    loop {
        let queued = if sequence < total {
            let slot = folder.take(1)[0];
            folder.put(slot, &payload(sequence));
            port.feed(seat, sequence, slot, pool, &live)?
        } else {
            false
        };
        if queued {
            sequence += 1;
            fed(sequence);
            // The port holds the slots of the cells fed and not taken.
            let held = folder.slots as usize - pool.free();
            assert!(held as u64 <= FEED_WINDOW, "the port holds {held} slots");
            // Until the seat serves this write its words are another's,
            // and the port counts no cell taken. `serving` is loaded first,
            // as the port loads it.
            if folder.watch.serving(WRITE_SEAT) != id {
                assert!(sequence <= FEED_WINDOW, "cell {sequence} fed ahead");
                continue;
            }
            // The counts are this pass's while the engine has followed
            // every rewind and the Agent counted none meanwhile.
            let pass = folder.word(Word::Pass);
            let now = folder.word(Word::Taken);
            let current = folder.watch.flags(WRITE_SEAT) == 0
                && pass == wrote.rewinds.len() as u64
                && pass == folder.word(Word::Pass);
            if current {
                assert!(now >= taken, "taken went from {taken} to {now}");
                assert!(now <= sequence, "{now} cells taken of {sequence} fed");
                assert!(
                    sequence - now <= FEED_WINDOW,
                    "cell {sequence} fed with {now} taken"
                );
                taken = now;
            }
            continue;
        }
        wrote.dropped += u64::from(sequence < total);
        // The write's end or a retry waits, or every cell is fed.
        match port.answer(seat, true, pool, &live)? {
            Some(Answer::Ack { next, status }) => {
                assert_eq!(status, RETRY);
                assert!(next < sequence, "a retry from {next} of {sequence} fed");
                wrote.rewinds.push(next);
                sequence = next;
                taken = next;
            }
            Some(Answer::Final {
                status,
                refused,
                response,
            }) => {
                wrote.status = status;
                wrote.refused = refused;
                wrote.response = response;
                return Ok(wrote);
            }
            None => panic!("a wait for an answer returned none"),
        }
    }
}
/// The payload of cell `sequence` of the scripted server's write `id` under
/// a table of `count` ranges: the table, or the made-up file's bytes at the
/// write's own place.
fn made_up(id: u64, request: &cell::Request, sequence: u64) -> Vec<u8> {
    if sequence == 0 {
        return file(id, request.count as usize * 16);
    }
    let (offset, bytes) =
        cell::write_cell(request.count as usize, request.length, sequence).unwrap();
    file((id << 32) + offset, bytes as usize)
}
/// Writes the made-up bytes of write `id` through the folder's port.
fn store_made_up(folder: &Folder, id: u64, request: &cell::Request) -> Result<Wrote, c_int> {
    store(
        folder,
        id,
        request,
        &|sequence| made_up(id, request, sequence),
        &|_| {},
    )
}
/// Asserts that the scripted server took exactly the cells of the folder's
/// write `id`, each with the bytes the engine prepared last.
fn landed(bench: &Bench, folder: &Folder, id: u64, request: &cell::Request) {
    let channel = folder.channel;
    let cells = bench.lane(move |stage| stage.model.written.remove(&(channel, id)));
    let cells = cells.expect("the write's last cell landed").cells;
    assert_eq!(cells.len() as u64, self::cells(request));
    for (sequence, payload) in cells {
        assert!(
            payload == made_up(id, request, sequence),
            "cell {sequence} of write {id} is not the write's"
        );
    }
}
/// Asserts that `wrote` is a write that ended right, with the record the
/// scripted server seals for it.
fn ended_right(wrote: &Wrote, id: u64, request: &cell::Request) {
    assert_eq!((wrote.status, wrote.refused), (0, false));
    let record = wrote.response.expect("a write's response");
    assert!(record == response(id, 0, request.handle, request.length));
}

/// Damages the payload of DATA cell `sequence` of request `id` on the wire,
/// the first `times` times an end sends it, and counts them.
fn damage(wire: &Wire, id: u64, sequence: u64, times: u32) -> Arc<AtomicU32> {
    let count = Arc::new(AtomicU32::new(0));
    let done = Arc::clone(&count);
    wire.tap(move |_, bytes| {
        let named = u32_at(bytes, 8) == KIND_DATA
            && u64_at(bytes, 16) == id
            && u64_at(bytes, 24) == sequence;
        if named && done.load(Ordering::Relaxed) < times {
            done.fetch_add(1, Ordering::Relaxed);
            bytes[HEADER] ^= 0x80;
        }
        Fate::Deliver
    });
    count
}

/// A batch of entries of 16 KiB, 64 KiB and a byte, and 1 MiB: the cells
/// the port reports ready hold the file's bytes in the slots the engine
/// listed, and `ready` moves entry by entry.
#[test]
fn a_batch_of_mixed_entries_is_ready_entry_by_entry() {
    let bench = Bench::new();
    let folder = bench.folder(CHANNEL, 64);
    let request = batch(&[
        (7, 100_000, 16 * 1024),
        (8, 5, 65_537),
        (9, 1 << 20, 1 << 20),
    ]);
    // Where each entry's cells end.
    let ends = [1, 3, 19];
    assert_eq!(cells(&request), 19);
    let seen = fetch(&folder, 11, &request, &file).unwrap();
    assert!(seen.iter().all(|ready| ends.contains(ready)), "{seen:?}");
    assert_eq!(seen.last(), Some(&19));
    assert_eq!(bench.acks(11), [(19, 0)]);
    assert_eq!(folder.port.state(), ATTACHED);
    bench.end(&[&folder]);
}

/// Two batches open at once, one on each read seat, and nothing else beside
/// them. The second ends while the first has no cell yet, its seat serves a
/// third beside the first, and the first then ends right.
#[test]
fn a_batch_runs_beside_a_batch() {
    let bench = Bench::new();
    let folder = bench.folder(CHANNEL, 128);
    let first = batch(&[(7, 0, 300_000), (7, 1 << 30, 1 << 20)]);
    let second = batch(&[(8, 4096, 4096), (8, 1 << 20, 65_536), (8, 9, 131_073)]);
    let third = batch(&[(9, 77, 500_000)]);
    // The server keeps the first batch's cells.
    bench.lane(|stage| stage.model.hold.insert(31, 0));
    let mut one = Reading::open(&folder, 31, &first);
    let mut two = Reading::open(&folder, 32, &second);
    // Two batches leave no seat, and a READ and a write run alone.
    let free = folder.pool.free();
    let slots = folder.take(8);
    assert_eq!(
        folder.port.open(33, &third, &slots, &live).err(),
        Some(libc::EBUSY)
    );
    let stream = read(7, 0, PAYLOAD);
    assert_eq!(
        folder.port.open(33, &stream, &slots[..1], &live).err(),
        Some(libc::EBUSY)
    );
    assert_eq!(
        folder.port.open_write(33, &write(7, 1, 1), &live).err(),
        Some(libc::EBUSY)
    );
    folder.pool.give(&slots);
    assert_eq!(folder.pool.free(), free);

    assert_eq!(two.follow(&folder, &file).unwrap().last(), Some(&5));
    two.close(&folder);
    assert_eq!(folder.port.look(one.seat), Ok(0));
    // What was refused drew no ID.
    let mut three = Reading::open(&folder, 33, &third);
    assert_eq!(three.follow(&folder, &file).unwrap().last(), Some(&8));
    three.close(&folder);
    assert_eq!(folder.port.look(one.seat), Ok(0));

    bench.lane(|stage| stage.release(31));
    let seen = one.follow(&folder, &file).unwrap();
    assert!(seen.iter().all(|ready| [5, 21].contains(ready)), "{seen:?}");
    one.close(&folder);
    let acks = [31, 32, 33].map(|id| bench.acks(id));
    assert_eq!(acks, [vec![(21, 0)], vec![(5, 0)], vec![(8, 0)]]);
    bench.end(&[&folder]);
}

/// A stream read of 24 MiB, one full window (384 cells): `ready` moves by
/// groups of 48 cells, one closing ACK finishes it with no mid-read ACK, and
/// every cell holds the file's bytes.
#[test]
fn a_stream_read_of_one_24mib_window_is_ready_group_by_group() {
    let bench = Bench::new();
    let folder = bench.folder(CHANNEL, 400);
    let total = READ_WINDOW;
    let request = read(7, 3 << 30, total * PAYLOAD);
    assert_eq!((total, request.length), (384, 24 << 20));
    let seen = fetch(&folder, 5, &request, &file).unwrap();
    assert!(
        seen.iter()
            .all(|&ready| u64::from(ready).is_multiple_of(GROUP)),
        "{seen:?}"
    );
    assert_eq!(seen.last(), Some(&384));
    assert_eq!(bench.acks(5), [(READ_WINDOW, 0)]);
    bench.end(&[&folder]);
}

/// A payload damaged on the wire, in a batch and in a stream read: the
/// Agent asks for the pass again from the unit, and the port only ever
/// reports cells that hold the file's bytes.
#[test]
fn a_damaged_payload_is_asked_for_again_and_never_reported() {
    let bench = Bench::new();
    let folder = bench.folder(CHANNEL, 400);
    // Entries of 2, 3, 16 and 1 cells: cell 3 is the second entry's.
    let request = batch(&[
        (7, 0, 70_000),
        (7, 1 << 20, 140_000),
        (7, 8 << 20, 1 << 20),
        (9, 0, 9),
    ]);
    let damaged = damage(&bench.wire, 3, 3, 1);
    let seen = fetch(&folder, 3, &request, &file).unwrap();
    assert!(
        seen.iter().all(|ready| [2, 5, 21, 22].contains(ready)),
        "{seen:?}"
    );
    assert_eq!(damaged.load(Ordering::Relaxed), 1);
    assert_eq!(bench.acks(3), [(2, RETRY), (22, 0)]);
    assert_eq!(folder.watch.get(0, Word::Retries), 1);

    // Cell 50 is in the second group, and it is bad as often as the protocol
    // allows.
    let total = 7 * GROUP + 2;
    let request = read(7, 1 << 40, total * PAYLOAD - 9);
    let damaged = damage(&bench.wire, 4, 50, RETRIES);
    let seen = fetch(&folder, 4, &request, &file).unwrap();
    assert!(
        seen.iter()
            .all(|&ready| u64::from(ready).is_multiple_of(GROUP) || u64::from(ready) == total),
        "{seen:?}"
    );
    assert_eq!(damaged.load(Ordering::Relaxed), RETRIES);
    assert_eq!(
        bench.acks(4),
        [(48, RETRY), (48, RETRY), (48, RETRY), (total, 0)]
    );
    assert_eq!(folder.port.state(), ATTACHED);
    bench.end(&[&folder]);
}

/// More bad passes in a row than the protocol allows: the read ends with
/// EIO, the cells the port reported until then hold the file's bytes, and
/// the folder's region is faulted with EIO, so every later call returns it
/// and the lane has not lost its transport: the passes were the server's,
/// and the link is up. The other folder on the link reads on.
#[test]
fn the_retry_limit_ends_the_read_and_then_the_folders_lane() {
    for stream in [false, true] {
        let bench = Bench::new();
        let folder = bench.folder(CHANNEL, 64);
        let other = bench.folder(OTHER, 64);
        let request = if stream {
            read(7, 0, 50 * PAYLOAD)
        } else {
            batch(&[(7, 0, 70_000), (7, 1 << 20, 140_000)])
        };
        // The read's second group, or the batch's second entry.
        let (bad, unit) = if stream { (49, 48) } else { (4, 2) };
        let damaged = damage(&bench.wire, 21, bad, u32::MAX);
        // The server keeps the pass it is asked for again until the engine
        // has seen the cells of the first one.
        bench.lane(move |stage| stage.model.hold.insert(21, u64::from(unit)));
        let mut reading = Reading::open(&folder, 21, &request);
        assert_eq!(reading.wait(&folder, unit, &file), Ok(unit));
        bench.lane(|stage| stage.release(21));
        assert_eq!(
            reading.wait(&folder, unit + 1, &file),
            Err(Fault::Failed(libc::EIO))
        );
        reading.abandon(&folder);
        // The channel closed after the seat ended, and the port with it.
        bench.until("the channel's end", |stage| stage.agent.lane.open() == 1);
        assert_eq!(folder.port.state(), FAULTED);
        assert!(!folder.port.lost());
        let slots = folder.take(1);
        let next = batch(&[(7, 0, 9)]);
        assert_eq!(
            folder.port.open(22, &next, &slots, &live).err(),
            Some(libc::EIO)
        );
        assert_eq!(
            folder.port.open_write(22, &write(7, 1, 1), &live).err(),
            Some(libc::EIO)
        );
        folder.pool.give(&slots);
        assert_eq!(damaged.load(Ordering::Relaxed), RETRIES + 1);
        // Three retry ACKs, and none after the fourth bad pass.
        let acks = bench.acks(21);
        assert_eq!(acks, [(u64::from(unit), RETRY); RETRIES as usize]);
        assert_eq!(folder.watch.get(0, Word::Retries), RETRIES);

        fetch(&other, 5, &request, &file).unwrap();
        assert_eq!(bench.lane(|stage| stage.agent.lane.retired()), None);
        bench.end(&[&folder, &other]);
    }
}

/// A read the server refuses is the port's refusal, with the server's
/// errno. Its seat serves the next read, and the port goes on.
#[test]
fn a_refused_read_is_the_ports_refusal() {
    let bench = Bench::new();
    let folder = bench.folder(CHANNEL, 64);
    for (id, request) in [
        (4, read(7, 0, 3 * PAYLOAD)),
        (6, batch(&[(7, 0, 9), (7, 9, 100_000)])),
    ] {
        bench.lane(move |stage| stage.model.refuse.insert(id, libc::EACCES));
        assert_eq!(
            fetch(&folder, id, &request, &file),
            Err(Fault::Refused(libc::EACCES))
        );
        assert_eq!(bench.acks(id), []);
        assert_eq!(folder.port.state(), ATTACHED);
        // The same request, on the same seat, under the next ID.
        fetch(&folder, id + 1, &request, &file).unwrap();
    }
    bench.end(&[&folder]);
}

/// Two hundred requests in a row on one folder's three seats, of every
/// operation: each read's cells are its own, by the request ID in their
/// headers and by their bytes, each write's response is its own, and no
/// call ever finds a word that no request of the port can have.
#[test]
fn seats_serve_two_hundred_requests_in_a_row() {
    let bench = Bench::new();
    let folder = bench.folder(CHANNEL, 256);
    let mut id = 0;
    let mut next = || {
        id += 1;
        id
    };
    let mut requests = 0;
    for round in 0_u64.. {
        if requests >= 200 {
            break;
        }
        let at = round * 77_777;
        match round % 4 {
            // A batch alone, then two side by side: both read seats.
            0 => {
                let request = batch(&[(7, at, 70_000 + round as u32), (8, at + 5, 9)]);
                let reading = Reading::open(&folder, next(), &request);
                // A look before the Agent took the OPEN finds the seat's
                // words of the request before, and reads none of them.
                let ready = folder.port.look(reading.seat).unwrap();
                assert!(ready <= 3);
                // The seat is closed the moment the read ended, and the
                // next round's OPEN follows at once.
                reading.end(&folder, &file);
                requests += 1;
            }
            1 => {
                let first = batch(&[(7, at, 200_000)]);
                let second = batch(&[(9, at + 1, 65_536), (9, at, 1)]);
                let mut one = Reading::open(&folder, next(), &first);
                let mut two = Reading::open(&folder, next(), &second);
                two.follow(&folder, &file).unwrap();
                one.follow(&folder, &file).unwrap();
                // The seats are closed in the order they were opened, so
                // the next round finds them the other way round.
                one.close(&folder);
                two.close(&folder);
                requests += 2;
            }
            // A stream read of a group and a few cells, alone.
            2 => {
                let cells = GROUP + 1 + round % 3;
                let request = read(7, at, cells * PAYLOAD - round);
                fetch(&folder, next(), &request, &file).unwrap();
                requests += 1;
            }
            // A write of a few cells, alone.
            _ => {
                let request = write(7, 1 + (round % 3) as u32, (2 + round % 5) * PAYLOAD - 1);
                let write = next();
                let wrote = store_made_up(&folder, write, &request).unwrap();
                ended_right(&wrote, write, &request);
                assert_eq!(wrote.rewinds, []);
                landed(&bench, &folder, write, &request);
                requests += 1;
            }
        }
        assert_eq!(folder.port.state(), ATTACHED);
        assert_eq!(folder.pool.free(), folder.slots as usize);
    }
    assert!(id >= 200);
    bench.end(&[&folder]);
}

/// A write of one cell of data: the server takes the table and the cell,
/// and the port's answer is the FINAL with the response record the server
/// sealed, field for field.
#[test]
fn a_write_of_one_cell_ends_with_the_servers_response() {
    let bench = Bench::new();
    let folder = bench.folder(CHANNEL, 64);
    let request = write(7, 1, 1000);
    let wrote = store_made_up(&folder, 17, &request).unwrap();
    assert_eq!(
        (wrote.status, wrote.refused, &wrote.rewinds, wrote.dropped),
        (0, false, &vec![], 0)
    );
    let record = Response(wrote.response.expect("a write's response"));
    assert!(record.valid(17));
    assert_eq!(
        (record.status(), record.handle(), record.transferred()),
        (0, 7, 1000)
    );
    // The fields the Agent does not judge are the server's too.
    assert!(record.0 == response(17, 0, 7, 1000));
    assert_eq!(bench.lane(|stage| stage.model.sequences(17)), [0, 1]);
    landed(&bench, &folder, 17, &request);
    // The seat serves the next write.
    let wrote = store_made_up(&folder, 18, &request).unwrap();
    ended_right(&wrote, 18, &request);
    bench.end(&[&folder]);
}

/// A write of more than two windows: the port never feeds a window past
/// the cells the Agent took, the Agent sends each window after the server's
/// ACK of the one before, and the server takes every cell once, in order.
#[test]
fn a_write_of_several_windows_keeps_to_the_feed_window() {
    let bench = Bench::new();
    let folder = bench.folder(CHANNEL, 256);
    let data = 2 * WRITE_WINDOW + 20;
    let request = write(7, 3, (data - 1) * PAYLOAD + 777);
    let total = cells(&request);
    assert!(total == data + 1 && total > 385);
    let wrote = store_made_up(&folder, 17, &request).unwrap();
    ended_right(&wrote, 17, &request);
    assert_eq!((&wrote.rewinds, wrote.dropped), (&vec![], 0));
    // The Agent took every cell, and none again.
    assert_eq!(
        (folder.word(Word::Taken), folder.word(Word::Pass)),
        (total, 0)
    );
    let (answered, sequences) =
        bench.lane(|stage| (stage.model.answered.clone(), stage.model.sequences(17)));
    assert_eq!(
        answered,
        [(17, 1 + WRITE_WINDOW, 0), (17, 1 + 2 * WRITE_WINDOW, 0)]
    );
    assert!(sequences.into_iter().eq(0..total));
    landed(&bench, &folder, 17, &request);
    bench.end(&[&folder]);
}

/// A write under a table of several ranges, and under the longest table,
/// which fills its cell: the table is cell 0 and is always checked, and the
/// data follows from cell 1.
#[test]
fn a_write_under_a_table_of_many_ranges() {
    let bench = Bench::new();
    let folder = bench.folder(CHANNEL, 64);
    let most = protocol::TLShareMaximumWriteExtents as u32;
    for (id, count) in [(40, 5), (41, most)] {
        let request = write(7, count, 9 * PAYLOAD + 123);
        let wrote = store_made_up(&folder, id, &request).unwrap();
        ended_right(&wrote, id, &request);
        // The scripted server asserts the table's place, length and check.
        landed(&bench, &folder, id, &request);
    }
    bench.end(&[&folder]);
}

/// The server finds windows of a write bad: the port's answer is the retry
/// with the cell the server named, the engine feeds again from there, and
/// the server ends with every cell right. The runs the port pushed before
/// it saw a rewind are dropped by the Agent.
#[test]
fn a_window_the_server_found_bad_is_fed_again_from_the_rewind() {
    let bench = Bench::new();
    let folder = bench.folder(CHANNEL, 256);
    let first = 1 + WRITE_WINDOW;
    let second = first + WRITE_WINDOW;
    let request = write(7, 2, (2 * WRITE_WINDOW + 30) * PAYLOAD);
    let total = cells(&request);
    // The first window is asked for again from its table, then from cell
    // 150, the second from its first cell, and the last, which the engine
    // has fed whole by then, from its sixth.
    bench.lane(move |stage| {
        stage.model.again = vec![
            (23, first, 0),
            (23, first, 150),
            (23, second, first),
            (23, total, second + 5),
        ];
    });
    let wrote = store_made_up(&folder, 23, &request).unwrap();
    ended_right(&wrote, 23, &request);
    assert_eq!(wrote.rewinds, [0, 150, first, second + 5]);
    assert_eq!(
        (
            folder.word(Word::Pass),
            folder.word(Word::Rewind),
            folder.word(Word::Retries),
            folder.word(Word::Taken)
        ),
        (4, second + 5, 4, total)
    );
    // The server took each window again from the cell it named.
    let expected = (0..first)
        .chain(0..first)
        .chain(150..second)
        .chain(first..total)
        .chain(second + 5..total);
    assert!(
        bench
            .lane(|stage| stage.model.sequences(23))
            .into_iter()
            .eq(expected)
    );
    landed(&bench, &folder, 23, &request);
    assert_eq!(folder.port.state(), ATTACHED);
    bench.end(&[&folder]);
}

/// The engine feeds ahead of a lane thread that runs late: a feed's length
/// of cells before the Agent took the write's OPEN, a run of one cell each
/// while the ring has a place to spare, and the cells that found none as
/// one run once it has. The Agent takes them all, in order.
#[test]
fn a_write_fed_ahead_of_a_late_lane_goes_out_in_runs() {
    let bench = Bench::new();
    let folder = bench.folder(CHANNEL, 256);
    let request = write(7, 1, 299 * PAYLOAD + 1);
    let total = cells(&request);
    // A write's runs leave two places of the ring free.
    let runs = region::TLRegionRingDescriptors as u32 - 2;
    let fed = Count::default();
    let gate = bench.stall();
    thread::scope(|scope| {
        let writing = scope.spawn(|| {
            let _clock = clock_hooks::slowed();
            let payload = |sequence| made_up(29, &request, sequence);
            store(&folder, 29, &request, &payload, &|cells| {
                fed.set(cells);
            })
        });
        // The next cell's place in the feed is the first cell's, which
        // the Agent has not taken: the engine waits.
        fed.reaches(FEED_WINDOW, "the write filling its feed");
        folder.asleep(WRITE_SEAT);
        // The ring holds the OPEN and a run for each of the first cells.
        assert_eq!(
            (folder.pushed(), folder.watch.serving(WRITE_SEAT)),
            (runs, 0)
        );
        drop(gate);
        let wrote = writing.join().unwrap().unwrap();
        ended_right(&wrote, 29, &request);
        assert_eq!(wrote.rewinds, []);
    });
    // The cells that waited for room went as one run of 99, so the port
    // pushed fewer descriptors than an OPEN and a run for each cell.
    assert!(u64::from(folder.pushed() - runs) <= total - FEED_WINDOW + 1);
    assert!(
        bench
            .lane(|stage| stage.model.sequences(29))
            .into_iter()
            .eq(0..total)
    );
    landed(&bench, &folder, 29, &request);
    bench.end(&[&folder]);
}

/// A write ends while the ring is full of its runs, under a lane thread
/// that runs late. The Agent drops those runs when it gets to them, and
/// until then they leave room in the ring for the requests that follow the
/// write: two batches open at once, and end right.
#[test]
fn the_runs_of_a_write_that_ended_leave_room_for_the_next_requests() {
    let bench = Bench::new();
    let folder = bench.folder(CHANNEL, 256);
    let request = write(7, 1, 299 * PAYLOAD + 1);
    // The server refuses the write, and its FINAL waits on the wire.
    bench.lane(|stage| stage.model.refuse.insert(1, libc::EACCES));
    bench.wire.tap(|end, bytes| {
        if end == 1 && u32_at(bytes, 8) == KIND_FINAL {
            Fate::Hold
        } else {
            Fate::Deliver
        }
    });
    let runs = region::TLRegionRingDescriptors as u32 - 2;
    let fed = Count::default();
    let (go, start) = mpsc::channel::<()>();
    let start = Mutex::new(start);
    let gate = thread::scope(|scope| {
        let writing = scope.spawn(|| {
            let _clock = clock_hooks::slowed();
            // The engine opens the write and prepares its first cell once
            // the test says so.
            let payload = |sequence| {
                if sequence == 0 {
                    let go = start.lock().unwrap().recv_timeout(LONG);
                    go.expect("the test let the write go");
                }
                Vec::new()
            };
            store(&folder, 1, &request, &payload, &|cells| {
                fed.set(cells);
            })
        });
        let wire = Arc::clone(&bench.wire);
        bench.until("the write's FINAL on the wire", move |_| {
            wire.posted(1).0 != 0
        });
        // The lane stops with the write begun and no cell fed, and the
        // engine feeds a feed's length of cells: its next cell waits for
        // the Agent, and the ring holds every run it has a place for.
        let gate = bench.stall();
        go.send(()).unwrap();
        fed.reaches(FEED_WINDOW, "the write filling its feed");
        folder.asleep(WRITE_SEAT);
        let full = folder.waiting();
        assert_eq!(full, runs);
        // The FINAL lands in the lane's next turn. Its first step takes
        // POPS runs, before the landing, and its feed POPS more, which it
        // drops: the write has ended.
        bench.wire.tap(|_, _| Fate::Deliver);
        bench.wire.release();
        let gate = bench.turn_once(gate);
        let wrote = writing.join().unwrap().unwrap();
        assert_eq!(
            (wrote.status, wrote.refused, wrote.response),
            (libc::EACCES as u32, true, None)
        );
        assert_eq!(folder.waiting(), full - 2 * POPS as u32);
        gate
    });
    // The lane has not turned since: the write's runs are in the ring.
    let first = batch(&[(7, 0, 300_000)]);
    let second = batch(&[(8, 4096, 4096), (8, 1 << 20, 65_536)]);
    let mut one = Reading::open(&folder, 2, &first);
    let mut two = Reading::open(&folder, 3, &second);
    drop(gate);
    assert_eq!(two.follow(&folder, &file).unwrap().last(), Some(&2));
    assert_eq!(one.follow(&folder, &file).unwrap().last(), Some(&5));
    one.close(&folder);
    two.close(&folder);
    assert_eq!(folder.port.state(), ATTACHED);
    bench.end(&[&folder]);
}

/// A write the server refuses is the port's FINAL with Refused, the
/// server's errno and no response, whatever the engine had fed. The seat
/// serves the next write.
#[test]
fn a_refused_write_is_the_ports_refusal() {
    let bench = Bench::new();
    let folder = bench.folder(CHANNEL, 256);
    let request = write(7, 1, 300 * PAYLOAD);
    bench.lane(|stage| stage.model.refuse.insert(50, libc::EACCES));
    let wrote = store_made_up(&folder, 50, &request).unwrap();
    assert_eq!(
        (wrote.status, wrote.refused, wrote.response),
        (libc::EACCES as u32, true, None)
    );
    assert_eq!(wrote.rewinds, []);
    assert_eq!(folder.port.state(), ATTACHED);
    let wrote = store_made_up(&folder, 51, &request).unwrap();
    ended_right(&wrote, 51, &request);
    landed(&bench, &folder, 51, &request);
    // No cell of the refused write passed the next one's REQUEST.
    bench.end(&[&folder]);
}

/// A read whose wait passes its deadline is given up, and nothing else is.
/// The server stops sending in the middle of the read: the port's wait
/// lapses, the port pushes the read's CANCEL, the Agent ends the read on
/// its seat and tells the server, and the wait returns ETIMEDOUT with the
/// port still alive. The cells that land for the read afterwards are
/// dropped: its slots hold what they held. The folder then reads again,
/// and the read of a second folder on the same lane, which waited in the
/// middle of its own data all along, ends right.
#[test]
fn a_read_that_times_out_is_cancelled_and_its_folder_and_lane_go_on() {
    let bench = Bench::new();
    let folder = bench.folder(CHANNEL, 400);
    let other = bench.folder(OTHER, 400);
    let total = READ_WINDOW;
    const HALF: u64 = 4 * GROUP;
    let asked = read(7, 1 << 33, total * PAYLOAD - 5);
    // The server sends each read's first half and keeps the rest.
    bench.lane(|stage| {
        stage.model.hold.insert(1000, HALF);
        stage.model.hold.insert(77, HALF);
    });
    let window = HALF as u32;
    let mut beside = Reading::open(&other, 77, &asked);
    assert_eq!(beside.wait(&other, window, &file), Ok(window));
    let mut reading = Reading::open(&folder, 1000, &asked);
    assert_eq!(reading.wait(&folder, window, &file), Ok(window));
    // Both reads' tails wait.
    bench.until("both tails kept", |stage| stage.model.held.len() == 2);

    let held = reading.snapshot(&folder, window);
    assert_eq!(
        reading.lapse(&folder, window + 1),
        Err(Fault::Failed(libc::ETIMEDOUT))
    );
    assert_eq!((folder.port.ended(), folder.port.state()), (0, ATTACHED));
    // The read is closed: its seat is free and its slots are the engine's.
    assert_eq!(
        folder.port.look(reading.seat),
        Err(Fault::Failed(libc::EINVAL))
    );
    bench.until("the CANCEL", |stage| stage.model.cancelled(CHANNEL, 1000));
    // The server ended the read with its FINAL, which the Agent took: the
    // folder's channel owes the link nothing, and the lane lives.
    bench.settle();
    assert_eq!(reading.snapshot(&folder, window), held);
    reading.abandon(&folder);
    let acks = bench.lane(|stage| (stage.model.acks(1000), stage.model.late));
    assert_eq!(acks, (vec![], 0));

    // The folder reads on.
    let next = batch(&[(7, 0, 300_000), (7, 1 << 30, 1 << 20)]);
    assert_eq!(
        fetch(&folder, 1001, &next, &file).unwrap().last(),
        Some(&21)
    );
    // The other folder's read never noticed: it was open all along, and
    // ends right once the server sends on.
    assert_eq!(other.port.look(beside.seat), Ok(window));
    bench.lane(|stage| stage.release(77));
    assert_eq!(beside.follow(&other, &file).unwrap().last(), Some(&384));
    beside.close(&other);
    assert_eq!((other.port.ended(), other.port.state()), (0, ATTACHED));
    assert_eq!(bench.lane(|stage| stage.agent.lane.retired()), None);
    assert_eq!(bench.lane(|stage| stage.agent.lane.open()), 2);
    bench.end(&[&folder, &other]);
}

/// A write whose wait passes its deadline is given up the same way: the
/// server takes the write's cells and never answers, the wait for its
/// FINAL lapses, and the port returns ETIMEDOUT with every slot it held
/// back in the pool. No cell of the write follows its CANCEL to the server,
/// and the folder's next write goes out whole.
#[test]
fn a_write_that_times_out_is_cancelled_and_its_folder_goes_on() {
    let bench = Bench::new();
    let folder = bench.folder(CHANNEL, 256);
    let Folder { port, pool, .. } = &folder;
    let request = write(7, 1, 9 * PAYLOAD);
    bench.lane(|stage| stage.model.mute.insert(60));
    let seat = port.open_write(60, &request, &live).unwrap();
    for sequence in 0..cells(&request) {
        let slot = folder.take(1)[0];
        folder.put(slot, &made_up(60, &request, sequence));
        assert_eq!(port.feed(seat, sequence, slot, pool, &live), Ok(true));
    }
    let answer = lapsing(|live| port.answer(seat, true, pool, live));
    assert_eq!(answer, Err(libc::ETIMEDOUT));
    assert_eq!((port.ended(), port.state()), (0, ATTACHED));
    assert_eq!(pool.free(), folder.slots as usize);
    assert_eq!(port.answer(seat, false, pool, &live), Err(libc::EINVAL));
    bench.until("the CANCEL", |stage| stage.model.cancelled(CHANNEL, 60));

    let next = write(7, 1, 300 * PAYLOAD);
    let wrote = store_made_up(&folder, 61, &next).unwrap();
    ended_right(&wrote, 61, &next);
    landed(&bench, &folder, 61, &next);
    assert_eq!(bench.lane(|stage| stage.model.late), 0);
    bench.end(&[&folder]);
}

/// Many writes that end before their last cell, by a refusal, by a file
/// error after some cells, and after a rewind. The engine feeds as fast as
/// the port lets it, so runs it pushed just before it saw the end or the
/// rewind are in the ring when the Agent gets there: the Agent drops them,
/// the folder's lane never fails, and the write after each one ends right.
#[test]
fn writes_that_end_early_never_fail_the_folders_lane() {
    let bench = Bench::new();
    let folder = bench.folder(CHANNEL, 256);
    let first = 1 + WRITE_WINDOW;
    let mut dropped = 0;
    for round in 0..240_u64 {
        let id = 2 * round + 1;
        let data = 200 + round * 37 % 170;
        let request = write(7, 1, data * PAYLOAD - round);
        let total = cells(&request);
        // The cells the server takes before it ends the write.
        let after = 1 + round * 53 % (total - 1);
        // One write in four is refused. One in eight ends right behind the
        // retry ACK of its first window, and one in eight after a retry
        // and some cells more. The others end after some cells.
        let refused = round % 4 == 0;
        let faint = round % 8 == 7;
        let rewound = faint || (round % 8 == 3 && after > first);
        let from = round * 29 % first;
        let bytes = if faint { 0 } else { (after - 1) * PAYLOAD };
        bench.lane(move |stage| {
            if refused {
                stage.model.refuse.insert(id, libc::EACCES);
            } else if faint {
                stage.model.faint.insert(id);
            } else {
                stage.model.early.insert(id, (after, libc::ENOSPC, bytes));
            }
            if rewound {
                stage.model.again = vec![(id, first, from)];
            }
        });
        // The cells' bytes are the server's to judge, and it judges none
        // of a write it ends early: the slots go as they are.
        let wrote = store(&folder, id, &request, &|_| Vec::new(), &|_| {}).unwrap();
        if refused {
            assert_eq!(
                (wrote.status, wrote.refused, wrote.response),
                (libc::EACCES as u32, true, None)
            );
        } else {
            assert_eq!((wrote.status, wrote.refused), (libc::ENOSPC as u32, false));
            let record = wrote.response.expect("a write's response");
            assert!(record == response(id, libc::ENOSPC, 7, bytes));
        }
        // The engine may see the write's end before the retry behind
        // which the end came.
        if !(faint && wrote.rewinds.is_empty()) {
            assert_eq!(wrote.rewinds, if rewound { vec![from] } else { vec![] });
        }
        dropped += wrote.dropped;
        assert_eq!(folder.port.state(), ATTACHED, "after write {id}");
        assert_eq!(folder.pool.free(), folder.slots as usize);
        // The next write leaves after no cell of the one that ended.
        let small = write(7, 1, 3 * PAYLOAD);
        let wrote = store_made_up(&folder, id + 1, &small).unwrap();
        ended_right(&wrote, id + 1, &small);
        landed(&bench, &folder, id + 1, &small);
    }
    // Some writes ended under the engine's feet.
    assert!(dropped != 0);
    let leftover = bench.lane(|stage| {
        let model = &stage.model;
        (model.early.len(), model.again.len(), model.faint.len())
    });
    assert_eq!(leftover, (0, 0, 0));
    bench.end(&[&folder]);
}

/// An Agent whose pool has two slots beside its receives': a call of the
/// channel that finds none queues nothing and loses nothing, a read's end
/// comes later than its last cell, and the port's reads and writes end
/// right all the same.
#[test]
fn an_agent_short_of_slots_only_slows_the_folder() {
    let bench = Bench::over(RECEIVES as u16 + 2);
    let folder = bench.folder(CHANNEL, 256);
    let first = batch(&[(7, 0, 300_000), (7, 1 << 30, 1 << 20)]);
    damage(&bench.wire, 3, 7, 1);
    assert_eq!(fetch(&folder, 3, &first, &file).unwrap().last(), Some(&21));
    let second = read(7, 5, (4 * GROUP + 3) * PAYLOAD);
    Reading::open(&folder, 4, &second).end(&folder, &file);
    let third = write(7, 1, 250 * PAYLOAD);
    bench.lane(|stage| stage.model.again = vec![(5, 1 + WRITE_WINDOW, 9)]);
    let wrote = store_made_up(&folder, 5, &third).unwrap();
    ended_right(&wrote, 5, &third);
    assert_eq!(wrote.rewinds, [9]);
    landed(&bench, &folder, 5, &third);
    assert_eq!(bench.acks(3), [(5, RETRY), (21, 0)]);
    assert_eq!(folder.port.state(), ATTACHED);
    bench.end(&[&folder]);
}

/// The lane retires while one folder's read and another folder's write
/// wait: each blocked call fails with EIO, whatever the lane retired with,
/// the regions are lost, and every later call returns EIO.
#[test]
fn a_lane_that_retires_fails_the_calls_that_wait_with_eio() {
    let bench = Bench::new();
    let reader = bench.folder(CHANNEL, 256);
    let writer = bench.folder(OTHER, 512);
    // The read stops after its first half, and the write's first window
    // is never answered.
    const HALF: u64 = 4 * GROUP;
    let asked = read(7, 1 << 20, (HALF + GROUP) * PAYLOAD);
    let stored = write(7, 1, 400 * PAYLOAD);
    bench.lane(|stage| {
        stage.model.hold.insert(1, HALF);
        stage.model.mute.insert(2);
    });
    let window = HALF as u32;
    let fed = Count::default();
    let (halfway, there) = mpsc::channel();
    thread::scope(|scope| {
        let reading = scope.spawn(|| {
            let _clock = clock_hooks::slowed();
            let mut reading = Reading::open(&reader, 1, &asked);
            assert_eq!(reading.wait(&reader, window, &file), Ok(window));
            halfway.send(()).unwrap();
            let result = reading.wait(&reader, window + 1, &file);
            reading.abandon(&reader);
            result
        });
        let writing = scope.spawn(|| {
            let _clock = clock_hooks::slowed();
            store(&writer, 2, &stored, &|_| Vec::new(), &|cells| {
                fed.set(cells);
            })
        });
        there.recv_timeout(LONG).expect("the read's first window");
        reader.asleep(0);
        // The Agent sent the write's first window whole, and the engine
        // fed a feed's length past it: its next cell waits for the Agent.
        let filled = 1 + WRITE_WINDOW + FEED_WINDOW;
        fed.reaches(filled, "the write filling its feed");
        writer.asleep(WRITE_SEAT);
        bench.until("the write's first window", |stage| {
            stage.model.sequences(2).len() as u64 == 1 + WRITE_WINDOW
        });
        assert_eq!(
            bench.lane(|stage| stage.agent.retire(libc::ENETDOWN)),
            libc::ENETDOWN
        );
        assert_eq!(reading.join().unwrap(), Err(Fault::Failed(libc::EIO)));
        assert_eq!(writing.join().unwrap(), Err(libc::EIO));
    });
    for folder in [&reader, &writer] {
        assert_eq!(folder.port.state(), LOST);
        assert!(folder.port.lost());
        let slots = folder.take(1);
        let next = batch(&[(7, 0, 9)]);
        assert_eq!(
            folder.port.open(9, &next, &slots, &live).err(),
            Some(libc::EIO)
        );
        folder.pool.give(&slots);
    }
    // The server took the write's first window and no cell more.
    let sequences = bench.lane(|stage| stage.model.sequences(2));
    assert!(sequences.into_iter().eq(0..=WRITE_WINDOW));
    // A port that ended keeps the slots of the cells it fed: the writer's
    // pool goes with its region.
    bench.end(&[&reader]);
}

/// The Agent lets a folder's channel go while the folder's port waits for
/// a read's cells: the wait fails, the region is detached, and the other
/// folder on the link reads on.
#[test]
fn a_channel_detached_under_a_waiting_port_fails_the_wait() {
    let bench = Bench::new();
    let folder = bench.folder(CHANNEL, 256);
    let other = bench.folder(OTHER, 64);
    const HALF: u64 = 4 * GROUP;
    let asked = read(7, 1 << 20, (HALF + GROUP) * PAYLOAD);
    bench.lane(|stage| stage.model.hold.insert(1, HALF));
    let window = HALF as u32;
    let (halfway, there) = mpsc::channel();
    thread::scope(|scope| {
        let reading = scope.spawn(|| {
            let _clock = clock_hooks::slowed();
            let mut reading = Reading::open(&folder, 1, &asked);
            assert_eq!(reading.wait(&folder, window, &file), Ok(window));
            halfway.send(()).unwrap();
            let result = reading.wait(&folder, window + 1, &file);
            reading.abandon(&folder);
            result
        });
        there.recv_timeout(LONG).expect("the read's first window");
        folder.asleep(0);
        bench.lane(|stage| drop(stage.agent.lane.detach(CHANNEL)));
        // A region the Agent let go names no errno.
        assert_eq!(reading.join().unwrap(), Err(Fault::Failed(libc::EIO)));
    });
    assert_eq!(folder.port.state(), DETACHED);
    assert_eq!(
        folder.port.open_write(2, &write(7, 1, 1), &live).err(),
        Some(libc::EIO)
    );
    let request = batch(&[(7, 5, 200_000)]);
    fetch(&other, 1, &request, &file).unwrap();
    assert_eq!(bench.lane(|stage| stage.agent.lane.retired()), None);
    bench.end(&[&folder, &other]);
}

/// A folder whose extension pushes what no port pushes is closed, alone:
/// its region is failed with EPROTO, and its port's wait fails with EIO, as
/// on any lane the Agent serves no more. The
/// second folder's stream read, half done on the same lane meanwhile, ends
/// with the file's bytes, and the link goes on.
#[test]
fn a_hostile_folder_is_closed_while_the_other_folder_reads_on() {
    let bench = Bench::new();
    let good = bench.folder(CHANNEL, 400);
    let total = READ_WINDOW;
    const HALF: u64 = 4 * GROUP;
    let asked = read(7, 1 << 33, total * PAYLOAD - 5);
    // The good folder's read stops after its first half.
    bench.lane(|stage| stage.model.hold.insert(1000, HALF));
    let mut reading = Reading::open(&good, 1000, &asked);
    let window = HALF as u32;
    assert_eq!(reading.wait(&good, window, &file), Ok(window));

    // What the hostile process pushes once its folder's batch is open on
    // seat 0: a FEED for a read's seat, an OPEN on the seat that serves the
    // batch, a CANCEL with a count, one of a request that was never
    // opened, and a FEED of a write that was never opened.
    let moves = [
        (FEED, 0, 1, 0, 1),
        (OPEN, 0, 2, 1, 0),
        (CANCEL, 0, 1, 1, 0),
        (CANCEL, 0, 2, 0, 0),
        (FEED, WRITE_SEAT as u32, 2, 0, 1),
    ];
    let mut folders = Vec::new();
    for (index, (operation, seat, id, a, b)) in moves.into_iter().enumerate() {
        let channel = OTHER + 2 * index as u32;
        let (bad, name) = bench.folder_named(channel, 64);
        // The server takes the batch and never answers it.
        let request = batch(&[(7, 0, 9)]);
        bench.lane(|stage| stage.model.mute.insert(1));
        thread::scope(|scope| {
            let waiting = scope.spawn(|| {
                let _clock = clock_hooks::slowed();
                let mut batch = Reading::open(&bad, 1, &request);
                let result = batch.wait(&bad, 1, &file);
                batch.abandon(&bad);
                result
            });
            bench.until("the batch's REQUEST", move |stage| {
                stage.model.asked(channel, 1)
            });
            bad.asleep(0);
            // The hostile process maps the region itself, after the port's
            // OPEN, and pushes through its own mapping.
            let raw = Region::open(&name.0, bad.watch.bytes()).unwrap();
            drop(name);
            let pushed = raw.push(Descriptor {
                operation,
                seat,
                id,
                a,
                b,
            });
            assert_eq!(pushed, Ok(()));
            assert_eq!(
                waiting.join().unwrap(),
                Err(Fault::Failed(libc::EIO)),
                "move {index}"
            );
        });
        assert_eq!(bad.port.state(), FAILED, "move {index}");
        assert_eq!(bad.watch.error(), libc::EPROTO as u32, "move {index}");
        let open = bench.lane(|stage| stage.agent.lane.open());
        assert_eq!(open, 1, "move {index}");
        folders.push(bad);
    }

    // The good folder's read was open all along, and ends right.
    assert_eq!(good.port.look(reading.seat), Ok(window));
    bench.lane(|stage| stage.release(1000));
    assert_eq!(reading.follow(&good, &file).unwrap().last(), Some(&384));
    reading.close(&good);
    assert_eq!(good.port.state(), ATTACHED);
    assert_eq!(bench.lane(|stage| stage.agent.lane.retired()), None);
    let mut all: Vec<&Folder> = folders.iter().collect();
    all.push(&good);
    bench.end(&all);
}

/// A fault of the server's closes the folder's channel alone, and the port
/// tells it from the loss of the lane's transport: the region is faulted
/// with EPROTO, the call that waits fails with that errno, the port ends
/// with it, and the lane is not lost, since the link is up. A read meets it
/// as a FINAL that is no refusal, and a write as a FINAL whose response
/// names another handle. The other folder on the link reads on.
#[test]
fn a_fault_of_the_servers_ends_the_port_with_its_errno_and_no_loss() {
    let bench = Bench::new();
    let good = bench.folder(CHANNEL, 64);
    let mut folders = Vec::new();
    for writes in [false, true] {
        let channel = OTHER + if writes { 2 } else { 0 };
        let bad = bench.folder(channel, 64);
        // The server takes the request and answers with nothing of its own.
        bench.lane(|stage| stage.model.mute.insert(1));
        let stored = write(7, 1, PAYLOAD);
        thread::scope(|scope| {
            let waiting = scope.spawn(|| {
                let _clock = clock_hooks::slowed();
                if writes {
                    return store_made_up(&bad, 1, &stored).err();
                }
                let mut batch = Reading::open(&bad, 1, &batch(&[(7, 0, 9)]));
                let result = batch.wait(&bad, 1, &file);
                batch.abandon(&bad);
                match result {
                    Err(Fault::Failed(code)) => Some(code),
                    other => panic!("the batch's wait returned {other:?}"),
                }
            });
            if writes {
                // The table and the write's one cell of data.
                bench.until("the write's cells", |stage| {
                    stage.model.sequences(1).len() == 2
                });
                bad.asleep(WRITE_SEAT);
            } else {
                bench.until("the batch's REQUEST", move |stage| {
                    stage.model.asked(channel, 1)
                });
                bad.asleep(0);
            }
            bench.lane(move |stage| {
                let server = stage.peer.as_mut().expect("the scripted server");
                if writes {
                    let other = response(1, 0, 8, PAYLOAD);
                    last(server, channel, 1, 0, false, Some(&other));
                } else {
                    last(server, channel, 1, libc::EACCES, false, None);
                }
            });
            assert_eq!(waiting.join().unwrap(), Some(libc::EPROTO), "{writes}");
        });
        assert_eq!(
            (bad.port.state(), bad.watch.error()),
            (FAULTED, libc::EPROTO as u32),
            "{writes}"
        );
        assert_eq!((bad.port.ended(), bad.port.lost()), (libc::EPROTO, false));
        let open = bench.lane(|stage| stage.agent.lane.open());
        assert_eq!(open, 1, "{writes}");
        folders.push(bad);
    }
    fetch(&good, 5, &batch(&[(7, 5, 200_000)]), &file).unwrap();
    assert_eq!(good.port.state(), ATTACHED);
    assert_eq!(bench.lane(|stage| stage.agent.lane.retired()), None);
    // A port that ended keeps the slots of the cells it fed: the writer's
    // pool goes with its region.
    bench.end(&[&folders[0], &good]);
}
