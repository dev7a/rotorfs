//! Made-up librdma for the readers' endpoints. This binary defines librdma's
//! device list, open, close, port and GID queries and resource calls, so the
//! static linker binds the core's calls to these and no case reaches a
//! device. The core posts and polls through its context's own ops, as the
//! SDK's inline calls do, so the functions below see each work request and
//! each poll: they serve the route proof, checking the client's proof frame
//! against the route, READs with their window and retry ACKs, and WRITEs with
//! their data SENDs and downlink answers, as the share server would. A READ
//! names a file an endpoint serves and stays within its lane-local size, or
//! is refused as the server refuses it; a BATCH is not served. A case can
//! make up the devices of the next list, play a route proof fault, refuse the
//! next read, fill data frames from each file's pattern as one lane of a
//! stripe serves it, damage a frame after its checksum, hold a post, a poll
//! or a data SEND, fail a read's post or an uplink post, fail a queue pair's
//! destruction or let the proof's deadline pass. Each endpoint is a made-up
//! device a reader's native owner armed for the next device list its thread
//! reads; endpoints live as long as the process.
use crate::{
    big_endian::{put_u32, put_u64, u32_at, u64_at},
    hooks::{DESTROYS, JUMPED, Signal, this_thread},
    peer::File,
    tcp::pattern,
};
use errno::{Errno, errno, set_errno};
use rotorfs_core::{
    ibv::{
        self, ibv_context, ibv_cq, ibv_device, ibv_gid, ibv_mr, ibv_pd, ibv_port_attr, ibv_qp,
        ibv_qp_attr, ibv_qp_init_attr, ibv_recv_wr, ibv_send_wr, ibv_wc,
    },
    protocol::{self, Downlink, Uplink},
};
use std::{
    cell::{Cell, UnsafeCell},
    collections::{HashMap, VecDeque},
    ffi::{CString, c_char, c_int, c_uint, c_ulong, c_void},
    mem, ptr,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicI32, AtomicUsize, Ordering},
    },
};

#[link(name = "z")]
unsafe extern "C" {
    fn crc32(crc: c_ulong, bytes: *const u8, length: c_uint) -> c_ulong;
}
pub(crate) fn checksum(bytes: &[u8]) -> u32 {
    continued(0, bytes)
}
fn continued(seed: u32, bytes: &[u8]) -> u32 {
    // SAFETY: a readable range of at most a frame.
    unsafe { crc32(c_ulong::from(seed), bytes.as_ptr(), bytes.len() as c_uint) as u32 }
}
/// A data frame's checksum: the CRC-32 of its header without the checksum,
/// continued over its payload when the header flags it.
pub(crate) fn data_sum(header: &[u8], payload: &[u8]) -> u32 {
    let sum = continued(checksum(&header[..36]), &header[40..64]);
    if u32_at(header, 40) & protocol::TLShareDataPayloadChecked as u32 != 0 {
        continued(sum, payload)
    } else {
        sum
    }
}
/// Flags a data header to check its payload and seals its checksum.
pub(crate) fn seal(header: &mut [u8], payload: &[u8]) {
    put_u32(header, 40, protocol::TLShareDataPayloadChecked as u32);
    let sum = data_sum(header, payload);
    put_u32(header, 36, sum);
}

/// How the route proof goes. The server's control side can send no
/// challenge, a wrong peer record or challenge, a wrong acceptance, or end
/// the channel after its challenge (peer.rs). The made-up device can carry
/// another GID than the route's, fail the proof's posts, damage the frame it
/// echoes or the completions it reports, or never complete the proof's
/// receive. NoChallenge and NoCompletion let the handshake thread's raw
/// clock jump past the proof deadline.
#[derive(Clone, Copy, PartialEq, Debug)]
pub(crate) enum ProofFault {
    None,
    NoChallenge,
    WrongPeerGid,
    WrongPeerGidIndex,
    WrongChallengeGid,
    ZeroChallengeNonce,
    WrongAcceptedNonce,
    ClosedControl,
    WrongLocalGid,
    NoCompletion,
    WrongResponseNonce,
    WrongResponseGid,
    NonzeroPadding,
    WrongReceiveOpcode,
    WrongReceiveId,
    ShortReceive,
    FailedSend,
    PostReceiveFailure,
    PostSendFailure,
}
/// The proof fault the next armed endpoint takes.
static NEXT_PROOF_FAULT: Mutex<ProofFault> = Mutex::new(ProofFault::None);
pub(crate) fn set_proof_fault(fault: ProofFault) {
    *NEXT_PROOF_FAULT.lock().unwrap() = fault;
}

/// A made-up device: its name, the GID its port carries, whether that port
/// is active, and the errno its protection domain's allocation fails with
/// (0 for none).
#[derive(Clone)]
pub(crate) struct Device {
    pub(crate) name: Vec<u8>,
    pub(crate) gid: [u8; 16],
    pub(crate) active: bool,
    pub(crate) pd_error: c_int,
}
impl Device {
    pub(crate) fn new(name: &[u8], gid: [u8; 16]) -> Self {
        Self {
            name: name.to_vec(),
            gid,
            active: true,
            pd_error: 0,
        }
    }
}
/// The devices the next device list a reader reads holds, in place of the
/// one device its route names.
static NEXT_DEVICES: Mutex<Option<Vec<Device>>> = Mutex::new(None);
pub(crate) fn offer(devices: Vec<Device>) {
    *NEXT_DEVICES.lock().unwrap() = Some(devices);
}

/// A call a case holds: the call signals `entered` and waits for `release`,
/// then fails.
#[derive(Default)]
pub(crate) struct Hold {
    pub(crate) entered: Signal,
    pub(crate) release: Signal,
}
/// How a refusal's first frame is damaged: not at all, by naming another
/// request, or by a wrong checksum.
#[derive(Clone, Copy, PartialEq)]
pub(crate) enum Damage {
    None,
    Request,
    Checksum,
}
/// The librdma records an endpoint hands out, at stable addresses.
struct Records {
    device: ibv_device,
    list: [*mut ibv_device; 2],
    context: ibv_context,
    pd: u64,
    mr: ibv_mr,
    send: ibv_cq,
    receive: ibv_cq,
    qp: ibv_qp,
    queues: u32,
}
/// A READ the server serves: the range it asks for, the refusal its first
/// group carries instead, which of the endpoint's reads it is, from 1, and
/// the pass the server sends with the retries it took there.
struct Transaction {
    handle: u64,
    offset: u64,
    length: u64,
    refused: Option<(u32, Damage)>,
    ordinal: u32,
    pass: (u64, u64),
    retries: u32,
}
const PAYLOAD: u64 = protocol::TLRangePayloadBytes as u64;
/// The server's pass from message `start`: up to a window of messages.
fn window(start: u64, messages: u64) -> (u64, u64) {
    (
        start,
        start + (messages - start).min(protocol::TLShareWindowMessages as u64),
    )
}
impl Transaction {
    fn messages(&self) -> u64 {
        self.length.div_ceil(PAYLOAD)
    }
    /// Message `sequence`'s file offset and payload length.
    fn message(&self, sequence: u64) -> (u64, usize) {
        (
            self.offset + sequence * PAYLOAD,
            (self.length - sequence * PAYLOAD).min(PAYLOAD) as usize,
        )
    }
}
/// The bytes of a file of `size` that lane `lane` of `lanes` serves, as the
/// share server counts them.
fn lane_size(size: u64, lanes: u32, lane: u32) -> u64 {
    let round = u64::from(lanes) * STRIPE;
    size / round * STRIPE
        + (size % round)
            .saturating_sub(u64::from(lane) * STRIPE)
            .min(STRIPE)
}
/// A WRITE in flight: its frame, the data SENDs of the current pass, and
/// the bytes its SENDs carried.
struct Flight {
    request: Uplink,
    sent: u64,
    data: Vec<u8>,
    /// The ranges its table named, once its first message arrived.
    extents: Vec<protocol::WriteExtent>,
}
/// How the server answers a write's pass: from its WRITE frame, the ranges
/// its table named, the messages the pass sent and the bytes the write has
/// carried so far. The answer is a WINDOW_ACK at the pass's end or a FINAL,
/// as the case's server would send.
pub(crate) type Answer =
    Box<dyn FnMut(&Uplink, &[protocol::WriteExtent], u64, &[u8]) -> Downlink + Send>;
/// What the server's side of the queue pair holds.
#[derive(Default)]
struct Server {
    proof_receive: usize,
    proof_send_pending: bool,
    proof_receive_pending: bool,
    proof_receives: u32,
    proof_sends: u32,
    proved: bool,
    /// Posted data receives: their work ID, address and length.
    posted: Vec<(u64, usize, u32)>,
    /// The posted downlink receive's address, or zero.
    downlink: usize,
    transactions: HashMap<u64, Transaction>,
    uplink_pending: bool,
    /// Write data SENDs awaiting their completions, in posting order.
    sends: VecDeque<u64>,
    write: Option<Flight>,
    answer: Option<Answer>,
    writes: u32,
    data_sends: u32,
    sequence: u64,
    frames: u32,
    scheduled: u64,
    produced: u64,
    fail_uplink: c_int,
    refuse: Option<(u32, Damage)>,
    hold_post: Option<Arc<Hold>>,
    fail_post: bool,
    hold_poll: Option<Arc<Hold>>,
    hold_send: Option<Arc<Hold>>,
    /// The READ at this offset whose delivery is held, and the request it
    /// became.
    hold_read: Option<(u64, Arc<Hold>)>,
    held: Option<(u64, Arc<Hold>)>,
    /// Every receive the server filled: its work ID, address and length.
    delivered: Vec<(u64, usize, u32)>,
    /// The READs taken, and the retry ACKs.
    reads: u32,
    retries: u32,
    /// What data frames carry: zeros, or the pattern of each handle's file
    /// at the offsets this lane serves among a stripe's lanes.
    stripe: Option<(u32, u32)>,
    /// A frame the server damages after its checksum: the read, the
    /// message and how many deliveries more.
    corrupt: Option<Corruption>,
    /// The lane-local size of each file the endpoint serves, by handle.
    files: HashMap<u64, u64>,
    /// Every work request the core posted, receive or send.
    requests: u32,
}
/// A data frame the server spoils: message `sequence` of the endpoint's
/// read `read`, for `remaining` deliveries.
#[derive(Clone, Copy)]
struct Corruption {
    read: u32,
    sequence: u64,
    remaining: u32,
}
impl Server {
    fn awaiting_ack(&self) -> bool {
        self.transactions.values().any(|t| t.refused.is_none())
    }
}
/// One made-up device and the endpoint created on it, for a route whose
/// server carries `server_gid`.
pub(crate) struct Endpoint {
    name: CString,
    gid: [u8; 16],
    server_gid: [u8; 16],
    active: bool,
    pd_error: c_int,
    proof: ProofFault,
    records: UnsafeCell<Records>,
    server: Mutex<Server>,
    /// Device opens and closes, and whether a protection domain was asked
    /// for: the device was selected.
    opened: AtomicUsize,
    closed: AtomicUsize,
    selected: AtomicBool,
    /// Signalled for each WRITE frame the server takes.
    pub(crate) written: Signal,
    /// The handles released, in release order: Q, M, S, R, P, C and L for
    /// the queue pair, memory region, completion queues, protection domain,
    /// context and list; q for a queue pair whose destruction failed.
    trace: Mutex<String>,
    /// The errno the first destructor call found.
    first_errno: Mutex<Option<c_int>>,
    /// The next queue pair destruction fails with this errno.
    fail_qp: AtomicI32,
    /// What a destructor checks before it releases.
    inspect: Mutex<Option<Box<dyn Fn() + Send>>>,
}
// SAFETY: the records are written before the endpoint is shared and then only
// through librdma's calls, which the core serializes per handle; the server
// state has its own lock.
unsafe impl Sync for Endpoint {}
// SAFETY: as above.
unsafe impl Send for Endpoint {}
static ENDPOINTS: Mutex<Vec<&'static Endpoint>> = Mutex::new(Vec::new());
/// A device list of several endpoints, null-terminated, at a stable address.
struct List(Box<[*mut ibv_device]>);
// SAFETY: the list is written before it is shared and never again.
unsafe impl Send for List {}
// SAFETY: as above.
unsafe impl Sync for List {}
static LISTS: Mutex<Vec<&'static List>> = Mutex::new(Vec::new());
/// What the next device list this thread reads holds.
#[derive(Clone, Copy)]
enum Armed {
    One(&'static Endpoint),
    Many(&'static List),
}
thread_local! {
    static ARMED: Cell<Option<Armed>> = const { Cell::new(None) };
}
/// A new endpoint on `device` toward the server GID `server`, recorded but
/// not armed.
fn endpoint(device: &Device, server: [u8; 16]) -> &'static Endpoint {
    // SAFETY: all-integer and pointer records, for which zero is valid.
    let records: Records = unsafe { mem::zeroed() };
    let proof = mem::replace(&mut *NEXT_PROOF_FAULT.lock().unwrap(), ProofFault::None);
    let endpoint: &'static Endpoint = Box::leak(Box::new(Endpoint {
        name: CString::new(device.name.clone()).unwrap(),
        gid: device.gid,
        server_gid: server,
        active: device.active,
        pd_error: device.pd_error,
        proof,
        records: UnsafeCell::new(records),
        server: Mutex::new(Server::default()),
        opened: AtomicUsize::new(0),
        closed: AtomicUsize::new(0),
        selected: AtomicBool::new(false),
        written: Signal::new(),
        trace: Mutex::new(String::new()),
        first_errno: Mutex::new(None),
        fail_qp: AtomicI32::new(0),
        inspect: Mutex::new(None),
    }));
    let own = ptr::from_ref(endpoint).cast_mut().cast::<c_void>();
    // SAFETY: the new endpoint's records, which nothing else sees yet.
    unsafe {
        let r = &mut *endpoint.records.get();
        r.list = [&raw mut r.device, ptr::null_mut()];
        r.context.device = &raw mut r.device;
        r.context.ops.poll_cq = Some(poll_cq);
        r.context.ops.post_send = Some(post_send);
        r.context.ops.post_recv = Some(post_recv);
        r.mr.lkey = 1;
        r.mr.context = &raw mut r.context;
        r.qp.context = &raw mut r.context;
        r.qp.qp_context = own;
        r.qp.qp_num = 7;
        r.send.context = &raw mut r.context;
        r.send.cq_context = own;
        r.receive.context = &raw mut r.context;
        r.receive.cq_context = own;
    }
    ENDPOINTS.lock().unwrap().push(endpoint);
    endpoint
}
/// A made-up device named `name` whose port carries `client`, on a route to
/// the server GID `server`, for the next device list this thread reads; or,
/// when a case offered devices, those devices, and the one of them named
/// `name` when there is one.
pub(crate) fn arm(name: &[u8], client: [u8; 16], server: [u8; 16]) -> &'static Endpoint {
    if let Some(devices) = NEXT_DEVICES.lock().unwrap().take() {
        let endpoints: Vec<_> = devices
            .iter()
            .map(|device| endpoint(device, server))
            .collect();
        let mut list: Vec<*mut ibv_device> = endpoints
            .iter()
            // SAFETY: each endpoint's live device record.
            .map(|endpoint| unsafe { &raw mut (*endpoint.records()).device })
            .collect();
        list.push(ptr::null_mut());
        let list: &'static List = Box::leak(Box::new(List(list.into_boxed_slice())));
        LISTS.lock().unwrap().push(list);
        ARMED.with(|armed| armed.set(Some(Armed::Many(list))));
        return endpoints
            .iter()
            .copied()
            .find(|endpoint| endpoint.name.as_bytes() == name)
            .unwrap_or(endpoints[0]);
    }
    let endpoint = endpoint(&Device::new(name, client), server);
    ARMED.with(|armed| armed.set(Some(Armed::One(endpoint))));
    endpoint
}
/// The last `count` endpoints armed, oldest first, whose readers may not
/// have connected.
pub(crate) fn recent(count: usize) -> Vec<&'static Endpoint> {
    let endpoints = ENDPOINTS.lock().unwrap();
    endpoints[endpoints.len() - count..].to_vec()
}
impl Endpoint {
    fn records(&self) -> *mut Records {
        self.records.get()
    }
    /// Whether `handle` is one of this endpoint's records.
    fn owns(&self, handle: *const c_void) -> bool {
        let r = self.records();
        // SAFETY: field addresses of the endpoint's live records.
        unsafe {
            [
                (&raw mut (*r).list).cast::<c_void>(),
                (&raw mut (*r).context).cast(),
                (&raw mut (*r).pd).cast(),
                (&raw mut (*r).mr).cast(),
                (&raw mut (*r).send).cast(),
                (&raw mut (*r).receive).cast(),
                (&raw mut (*r).qp).cast(),
                (&raw mut (*r).device).cast(),
            ]
        }
        .contains(&handle.cast_mut())
    }
    pub(crate) fn trace(&self) -> String {
        self.trace.lock().unwrap().clone()
    }
    pub(crate) fn first_errno(&self) -> Option<c_int> {
        *self.first_errno.lock().unwrap()
    }
    pub(crate) fn fail_qp(&self, error: c_int) {
        self.fail_qp.store(error, Ordering::SeqCst);
    }
    pub(crate) fn inspect(&self, check: impl Fn() + Send + 'static) {
        *self.inspect.lock().unwrap() = Some(Box::new(check));
    }
    /// Device opens and closes, and whether a protection domain was asked
    /// for on the device.
    pub(crate) fn opens(&self) -> (usize, usize) {
        (
            self.opened.load(Ordering::SeqCst),
            self.closed.load(Ordering::SeqCst),
        )
    }
    pub(crate) fn selected(&self) -> bool {
        self.selected.load(Ordering::SeqCst)
    }
    /// The route proof's receives and sends posted.
    pub(crate) fn proof_posts(&self) -> (u32, u32) {
        let server = self.server.lock().unwrap();
        (server.proof_receives, server.proof_sends)
    }
    /// Uplink frames served, and whether a READ awaits its last ACK.
    pub(crate) fn frames(&self) -> u32 {
        self.server.lock().unwrap().frames
    }
    pub(crate) fn awaiting_ack(&self) -> bool {
        self.server.lock().unwrap().awaiting_ack()
    }
    /// The bytes every READ asked for, and the payload bytes the server
    /// delivered.
    pub(crate) fn traffic(&self) -> (u64, u64) {
        let server = self.server.lock().unwrap();
        (server.scheduled, server.produced)
    }
    /// The work requests the core posted on the endpoint's queue pair.
    pub(crate) fn requests(&self) -> u32 {
        self.server.lock().unwrap().requests
    }
    /// The READs the server took, and the retry ACKs.
    pub(crate) fn reads(&self) -> (u32, u32) {
        let server = self.server.lock().unwrap();
        (server.reads, server.retries)
    }
    /// The endpoint serves `files` as lane `lane` of `lanes` does: a READ of
    /// one of them stays within the bytes that lane holds.
    pub(crate) fn serve_files(&self, files: &[File], lanes: u32, lane: u32) {
        let mut server = self.server.lock().unwrap();
        for file in files {
            server
                .files
                .insert(file.handle, lane_size(file.size, lanes, lane));
        }
    }
    /// Data frames carry the pattern of each handle's file at the offsets
    /// lane `lane` of `lanes` serves, in place of zeros.
    pub(crate) fn serve_pattern(&self, lanes: u32, lane: u32) {
        self.server.lock().unwrap().stripe = Some((lanes, lane));
    }
    /// Message `sequence` of this endpoint's `read`th READ, from 1, is
    /// damaged after its checksum on its next `times` deliveries.
    pub(crate) fn corrupt(&self, read: u32, sequence: u64, times: u32) {
        self.server.lock().unwrap().corrupt = Some(Corruption {
            read,
            sequence,
            remaining: times,
        });
    }
    /// Every receive the server filled, oldest first: its work ID, the
    /// address of its registered slot and its length.
    pub(crate) fn delivered(&self) -> Vec<(u64, usize, u32)> {
        self.server.lock().unwrap().delivered.clone()
    }
    /// The WRITE frames and the write data SENDs the server took.
    pub(crate) fn writes(&self) -> (u32, u32) {
        let server = self.server.lock().unwrap();
        (server.writes, server.data_sends)
    }
    /// The next uplink post fails with `error`.
    pub(crate) fn fail_uplink(&self, error: c_int) {
        self.server.lock().unwrap().fail_uplink = error;
    }
    pub(crate) fn uplink_failure_pending(&self) -> bool {
        self.server.lock().unwrap().fail_uplink != 0
    }
    /// The next READ is refused with `status`: its first group is filled
    /// with refusal frames, the first damaged as `damage` says.
    pub(crate) fn refuse_next(&self, status: u32, damage: Damage) {
        self.server.lock().unwrap().refuse = Some((status, damage));
    }
    /// How the server answers each pass of the writes that follow; a case
    /// that writes says.
    pub(crate) fn answer_writes(
        &self,
        answer: impl FnMut(&Uplink, &[protocol::WriteExtent], u64, &[u8]) -> Downlink + Send + 'static,
    ) {
        self.server.lock().unwrap().answer = Some(Box::new(answer));
    }
    /// Holds the first receive post of the next READ, which then fails.
    pub(crate) fn hold_post(&self) -> Arc<Hold> {
        let hold = Arc::new(Hold::default());
        self.server.lock().unwrap().hold_post = Some(Arc::clone(&hold));
        hold
    }
    /// The first receive post of the next READ fails with EIO.
    pub(crate) fn fail_post(&self) {
        self.server.lock().unwrap().fail_post = true;
    }
    /// Holds the next receive poll that has receives to wait for, which then
    /// fails.
    pub(crate) fn hold_poll(&self) -> Arc<Hold> {
        let hold = Arc::new(Hold::default());
        self.server.lock().unwrap().hold_poll = Some(Arc::clone(&hold));
        hold
    }
    /// Holds the first poll for the frames of the next READ at `offset`,
    /// which then delivers them.
    pub(crate) fn hold_read(&self, offset: u64) -> Arc<Hold> {
        let hold = Arc::new(Hold::default());
        self.server.lock().unwrap().hold_read = Some((offset, Arc::clone(&hold)));
        hold
    }
    /// Holds the next write data SEND's post, which then fails with EIO.
    pub(crate) fn hold_send(&self) -> Arc<Hold> {
        let hold = Arc::new(Hold::default());
        self.server.lock().unwrap().hold_send = Some(Arc::clone(&hold));
        hold
    }
    /// A destructor's record: the check, the first errno, the trace entry.
    fn release(&self, entry: char) {
        if let Some(check) = &*self.inspect.lock().unwrap() {
            check();
        }
        self.first_errno.lock().unwrap().get_or_insert(errno().0);
        self.trace.lock().unwrap().push(entry);
        DESTROYS.fetch_add(1, Ordering::SeqCst);
        // Teardown keeps its own errno across these calls.
        set_errno(Errno(libc::ENOSPC));
    }
}
/// The endpoint `handle` belongs to.
fn owning(handle: *const c_void) -> &'static Endpoint {
    ENDPOINTS
        .lock()
        .unwrap()
        .iter()
        .copied()
        .find(|endpoint| endpoint.owns(handle))
        .expect("a handle of a made-up endpoint")
}
/// The endpoint a queue pair or completion queue names in its context.
fn named(context: *mut c_void) -> &'static Endpoint {
    // SAFETY: arm stored the endpoint's address, which is never freed.
    unsafe { &*context.cast::<Endpoint>() }
}

// MARK: Devices and resources

/// # Safety
/// ibv_get_device_list's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_get_device_list(count: *mut c_int) -> *mut *mut ibv_device {
    let Some(armed) = ARMED.with(Cell::take) else {
        set_errno(Errno(libc::ENODEV));
        return ptr::null_mut();
    };
    // SAFETY: the caller's count and the armed list, which lives as long as
    // the process.
    unsafe {
        match armed {
            Armed::One(endpoint) => {
                *count = 1;
                (*endpoint.records()).list.as_mut_ptr()
            }
            Armed::Many(list) => {
                *count = list.0.len() as c_int - 1;
                list.0.as_ptr().cast_mut()
            }
        }
    }
}
/// # Safety
/// ibv_free_device_list's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_free_device_list(list: *mut *mut ibv_device) {
    let many = LISTS
        .lock()
        .unwrap()
        .iter()
        .any(|known| ptr::eq(known.0.as_ptr(), list));
    if !many {
        owning(list.cast()).release('L');
    }
}
/// # Safety
/// ibv_get_device_name's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_get_device_name(device: *mut ibv_device) -> *const c_char {
    owning(device.cast()).name.as_ptr()
}
/// # Safety
/// ibv_open_device's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_open_device(device: *mut ibv_device) -> *mut ibv_context {
    let endpoint = owning(device.cast());
    endpoint.opened.fetch_add(1, Ordering::SeqCst);
    // SAFETY: the endpoint's live context record.
    unsafe { &raw mut (*endpoint.records()).context }
}
/// # Safety
/// ibv_close_device's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_close_device(context: *mut ibv_context) -> c_int {
    let endpoint = owning(context.cast());
    endpoint.closed.fetch_add(1, Ordering::SeqCst);
    endpoint.release('C');
    0
}
/// librdma's port state for a port that is down.
const PORT_DOWN: u32 = 1;
/// The exported compatibility entry, which the SDK's macro reaches for a
/// context that is not extended, as every made-up one is.
///
/// # Safety
/// ibv_query_port's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_query_port(
    context: *mut ibv_context,
    port: u8,
    attributes: *mut ibv_port_attr,
) -> c_int {
    assert_eq!(port, 1);
    let endpoint = owning(context.cast());
    // SAFETY: the caller's writable record.
    unsafe {
        (*attributes).state = if endpoint.active {
            ibv::IBV_PORT_ACTIVE
        } else {
            PORT_DOWN
        };
        (*attributes).lid = 1;
    }
    0
}
/// # Safety
/// ibv_query_gid's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_query_gid(
    context: *mut ibv_context,
    port: u8,
    index: c_int,
    gid: *mut ibv_gid,
) -> c_int {
    assert_eq!((port, index), (1, 1));
    let endpoint = owning(context.cast());
    let mut value = endpoint.gid;
    if endpoint.proof == ProofFault::WrongLocalGid {
        value[0] ^= 1;
    }
    // SAFETY: the caller's writable GID.
    unsafe { (*gid).raw = value };
    0
}
/// # Safety
/// ibv_alloc_pd's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_alloc_pd(context: *mut ibv_context) -> *mut ibv_pd {
    let endpoint = owning(context.cast());
    endpoint.selected.store(true, Ordering::SeqCst);
    if endpoint.pd_error != 0 {
        set_errno(Errno(endpoint.pd_error));
        return ptr::null_mut();
    }
    // SAFETY: the endpoint's live records.
    unsafe { (&raw mut (*endpoint.records()).pd).cast() }
}
/// # Safety
/// ibv_dealloc_pd's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_dealloc_pd(pd: *mut ibv_pd) -> c_int {
    owning(pd.cast()).release('P');
    0
}
/// # Safety
/// ibv_reg_mr's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_reg_mr(
    pd: *mut ibv_pd,
    slab: *mut c_void,
    length: usize,
    access: c_int,
) -> *mut ibv_mr {
    assert_eq!(access as u32, ibv::IBV_ACCESS_LOCAL_WRITE);
    let endpoint = owning(pd.cast());
    // SAFETY: the endpoint's live records.
    unsafe {
        let r = endpoint.records();
        (*r).mr.addr = slab;
        (*r).mr.length = length;
        &raw mut (*r).mr
    }
}
/// # Safety
/// ibv_dereg_mr's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_dereg_mr(mr: *mut ibv_mr) -> c_int {
    owning(mr.cast()).release('M');
    0
}
/// # Safety
/// ibv_create_cq's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_create_cq(
    context: *mut ibv_context,
    _: c_int,
    queue_context: *mut c_void,
    channel: *mut c_void,
    vector: c_int,
) -> *mut ibv_cq {
    assert!(queue_context.is_null() && channel.is_null() && vector == 0);
    let endpoint = owning(context.cast());
    // SAFETY: the endpoint's live records; the core creates the send queue
    // first.
    unsafe {
        let r = endpoint.records();
        (*r).queues += 1;
        if (*r).queues == 1 {
            &raw mut (*r).send
        } else {
            &raw mut (*r).receive
        }
    }
}
/// # Safety
/// ibv_destroy_cq's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_destroy_cq(cq: *mut ibv_cq) -> c_int {
    let endpoint = owning(cq.cast());
    // SAFETY: the endpoint's live records.
    let send = ptr::eq(cq, unsafe { &raw mut (*endpoint.records()).send });
    endpoint.release(if send { 'S' } else { 'R' });
    0
}
/// # Safety
/// ibv_create_qp's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_create_qp(
    pd: *mut ibv_pd,
    attributes: *mut ibv_qp_init_attr,
) -> *mut ibv_qp {
    // SAFETY: the caller's readable attributes.
    assert_eq!(unsafe { (*attributes).qp_type }, ibv::IBV_QPT_UC);
    let endpoint = owning(pd.cast());
    // SAFETY: the endpoint's live records.
    unsafe { &raw mut (*endpoint.records()).qp }
}
/// # Safety
/// ibv_destroy_qp's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_destroy_qp(qp: *mut ibv_qp) -> c_int {
    let endpoint = owning(qp.cast());
    let error = endpoint.fail_qp.swap(0, Ordering::SeqCst);
    endpoint.release(if error == 0 { 'Q' } else { 'q' });
    error
}
/// A reader's endpoint keeps the capacity it was created with.
///
/// # Safety
/// ibv_query_qp's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_query_qp(
    _: *mut ibv_qp,
    _: *mut ibv_qp_attr,
    _: c_int,
    _: *mut ibv_qp_init_attr,
) -> c_int {
    panic!("a reader's queue pair is not queried");
}
/// INIT, then the RTR and RTS moves toward the server's peer record. The
/// proof waits for its challenge from RTS on: a NoChallenge endpoint's
/// thread finds its deadline passed there.
///
/// # Safety
/// ibv_modify_qp's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_modify_qp(
    qp: *mut ibv_qp,
    attributes: *mut ibv_qp_attr,
    _: c_int,
) -> c_int {
    let endpoint = named(
        // SAFETY: the endpoint's queue pair.
        unsafe { (*qp).qp_context },
    );
    // SAFETY: the caller's readable attributes and the endpoint's queue pair.
    unsafe {
        let state = (*attributes).qp_state;
        assert_eq!(state, (*qp).state + 1, "each move from the state before");
        (*qp).state = state;
        if state == ibv::IBV_QPS_RTS && endpoint.proof == ProofFault::NoChallenge {
            JUMPED.store(this_thread(), Ordering::SeqCst);
        }
    }
    0
}

// MARK: The queue pair's ops

const FRAME: usize = protocol::TLRangeFrameBytes as usize;
const STRIPE: u64 = protocol::TLShareReadStripeBytes as u64;
const CONTROL: usize = protocol::TLShareControlFrameBytes as usize;
const HEADER: usize = size_of::<protocol::TLShareDataHeader>();

unsafe extern "C" fn post_recv(
    qp: *mut ibv_qp,
    wr: *mut ibv_recv_wr,
    _: *mut *mut ibv_recv_wr,
) -> c_int {
    // SAFETY: the endpoint's queue pair and the caller's one request.
    let (endpoint, wr) = unsafe { (named((*qp).qp_context), &*wr) };
    assert!(wr.next.is_null() && wr.num_sge == 1);
    // SAFETY: the request's one entry.
    let sge = unsafe { &*wr.sg_list };
    let mut server = endpoint.server.lock().unwrap();
    server.requests += 1;
    if !server.proved {
        assert!(wr.wr_id == 2 && sge.length as usize == FRAME && server.proof_receive == 0);
        assert_eq!(server.proof_sends, 0, "the proof's receive is posted first");
        if endpoint.proof == ProofFault::PostReceiveFailure {
            return libc::ENOMEM;
        }
        server.proof_receives += 1;
        server.proof_receive = sge.addr as usize;
        return 0;
    }
    if wr.wr_id == protocol::TLShareDownlinkWorkID as u64 {
        // A write's downlink receive, one at a time, with no data SEND in
        // flight.
        assert!(sge.length as usize == CONTROL && server.downlink == 0);
        assert!(server.sends.is_empty());
        server.downlink = sge.addr as usize;
        return 0;
    }
    if server.posted.is_empty() && std::mem::take(&mut server.fail_post) {
        return libc::EIO;
    }
    if server.posted.is_empty()
        && let Some(hold) = server.hold_post.take()
    {
        drop(server);
        hold.entered.signal();
        assert!(hold.release.wait(5.0), "the case released the post");
        return libc::EIO;
    }
    server
        .posted
        .push((wr.wr_id, sge.addr as usize, sge.length));
    0
}
/// The client's proof frame, checked against the record the server expects
/// rather than with the client's own validator: the challenge's nonce
/// between the route's GIDs, in the client's role, and nothing after it.
fn check_proof(endpoint: &Endpoint, frame: &[u8]) {
    let mut expected = [0u8; 80];
    put_u32(&mut expected, 0, protocol::TLShareRDMAProofMagic as u32);
    put_u32(&mut expected, 4, protocol::TLShareRDMAProofVersion as u32);
    put_u32(&mut expected, 8, protocol::TLShareRDMAProofClient as u32);
    expected[16..48].fill(0x63);
    expected[48..64].copy_from_slice(&endpoint.gid);
    expected[64..80].copy_from_slice(&endpoint.server_gid);
    assert_eq!(frame[..80], expected, "the client's proof record");
    assert!(
        frame[80..].iter().all(|byte| *byte == 0),
        "the proof frame's padding"
    );
}
/// The server's echo of the client's proof frame, into the receive it
/// posted, with the fault the endpoint plays.
fn answer_proof(endpoint: &Endpoint, server: &mut Server, frame: &[u8]) {
    // SAFETY: the posted receive's registered frame, distinct from this one.
    let answer = unsafe { std::slice::from_raw_parts_mut(server.proof_receive as *mut u8, FRAME) };
    answer.copy_from_slice(frame);
    put_u32(answer, 8, protocol::TLShareRDMAProofServer as u32);
    match endpoint.proof {
        ProofFault::WrongResponseNonce => answer[16] ^= 1,
        ProofFault::WrongResponseGid => answer[64] ^= 1,
        ProofFault::NonzeroPadding => answer[FRAME - 1] = 1,
        _ => {}
    }
    server.proof_send_pending = true;
    server.proof_receive_pending = true;
}
/// A READ, WRITE or ACK the client sent on the uplink.
fn serve_uplink(endpoint: &Endpoint, server: &mut Server, uplink: Uplink) {
    match uplink.kind {
        protocol::TLShareUplinkRead => {
            assert_eq!(uplink.ack_request, 0, "a READ follows nothing");
            server.scheduled += uplink.length;
            if server
                .hold_read
                .as_ref()
                .is_some_and(|(offset, _)| *offset == uplink.offset)
            {
                let (_, hold) = server.hold_read.take().unwrap();
                server.held = Some((uplink.request, hold));
            }
            // The server's preflight: a handle it serves, and a range within
            // the bytes this lane holds of the file.
            let preflight = match server.files.get(&uplink.handle) {
                None => Some(libc::EBADF as u32),
                Some(&size) if uplink.offset > size || uplink.length > size - uplink.offset => {
                    Some(libc::EIO as u32)
                }
                Some(_) => None,
            };
            let refused = server
                .refuse
                .take()
                .or(preflight.map(|status| (status, Damage::None)));
            server.reads += 1;
            let ordinal = server.reads;
            server.transactions.insert(
                uplink.request,
                Transaction {
                    handle: uplink.handle,
                    offset: uplink.offset,
                    length: uplink.length,
                    refused,
                    ordinal,
                    pass: window(0, uplink.length.div_ceil(PAYLOAD)),
                    retries: 0,
                },
            );
        }
        protocol::TLShareUplinkReadAck => {
            let transaction = server
                .transactions
                .get_mut(&uplink.ack_request)
                .expect("an ACK of a READ in flight");
            let messages = transaction.messages();
            let (start, end) = transaction.pass;
            // What the server's read_ack takes: a success at the pass's end,
            // or a retry from inside the pass while retries remain.
            if uplink.ack_status == 0 {
                assert_eq!(uplink.ack_next, end, "a window ACK at its pass's end");
                if end == messages {
                    server.transactions.remove(&uplink.ack_request);
                } else {
                    transaction.pass = window(end, messages);
                    transaction.retries = 0;
                }
            } else {
                assert_eq!(uplink.ack_status, libc::EBADMSG as u32, "a retry ACK");
                assert!(
                    start <= uplink.ack_next && uplink.ack_next < end,
                    "a retry from inside its pass"
                );
                assert!(
                    u64::from(transaction.retries) < protocol::TLShareMaximumRetries as u64,
                    "a retry the server still takes"
                );
                // The client checks a group of messages at once and retries
                // from the first message of the group the server damaged.
                if let Some(corrupt) = server.corrupt
                    && corrupt.read == transaction.ordinal
                {
                    let group = corrupt.sequence / protocol::TLRangeDepth as u64
                        * protocol::TLRangeDepth as u64;
                    assert_eq!(uplink.ack_next, group, "the damaged message's group");
                }
                transaction.retries += 1;
                transaction.pass = window(uplink.ack_next, messages);
                server.retries += 1;
            }
        }
        protocol::TLShareUplinkWrite => {
            // The downlink receive is posted before the WRITE; no read is open.
            assert!(server.downlink != 0 && server.write.is_none());
            assert!(!server.awaiting_ack(), "no read is open beside a write");
            server.writes += 1;
            server.write = Some(Flight {
                request: uplink,
                sent: 0,
                data: vec![0; uplink.length as usize],
                extents: Vec::new(),
            });
            endpoint.written.signal();
        }
        kind => panic!("an unserved uplink kind {kind}"),
    }
}
/// The length of message `sequence` of the WRITE in flight on the wire.
fn message_bytes(server: &Server, sequence: u64) -> usize {
    let request = server.write.as_ref().expect("a WRITE in flight").request;
    HEADER + protocol::write_payload(sequence, request.count, request.length)
}
/// One SEND of the WRITE in flight, checked as the server's codec would: its
/// table, whose ranges the flight keeps, or data, copied into the write's
/// bytes.
fn take_data(server: &mut Server, id: u64, frame: &[u8]) {
    let flight = server.write.as_mut().expect("a WRITE in flight");
    let sequence = id & 0xffff_ffff;
    let relative = protocol::write_data_offset(sequence);
    let length = protocol::write_payload(sequence, flight.request.count, flight.request.length);
    assert_eq!(id >> 32, flight.request.request, "the SEND's request");
    assert_eq!(u32_at(frame, 0) as u64, protocol::TLShareDataMagic as u64);
    assert_eq!(
        u32_at(frame, 4) as u64,
        protocol::TLShareProtocolVersion as u64
    );
    assert_eq!(u64_at(frame, 8), flight.request.request);
    assert_eq!(u64_at(frame, 16), sequence);
    assert_eq!(u64_at(frame, 24), relative);
    assert_eq!(u32_at(frame, 32) as usize, length);
    let payload = &frame[HEADER..HEADER + length];
    assert_eq!(
        u32_at(frame, 36),
        data_sum(&frame[..HEADER], payload),
        "the SEND's checksum"
    );
    if sequence == 0 {
        flight.extents =
            protocol::write_extents(payload, flight.request.count, flight.request.length)
                .expect("a valid table");
    } else {
        flight.data[relative as usize..relative as usize + length].copy_from_slice(payload);
    }
    flight.sent += 1;
    server.data_sends += 1;
    server.sends.push_back(id);
}
unsafe extern "C" fn post_send(
    qp: *mut ibv_qp,
    wr: *mut ibv_send_wr,
    _: *mut *mut ibv_send_wr,
) -> c_int {
    // SAFETY: the endpoint's queue pair and the caller's one request.
    let (endpoint, wr) = unsafe { (named((*qp).qp_context), &*wr) };
    assert!(wr.next.is_null() && wr.num_sge == 1);
    assert!(wr.opcode == ibv::IBV_WR_SEND && wr.send_flags == ibv::IBV_SEND_SIGNALED);
    // SAFETY: the request's one entry and its registered frame, which the
    // post lends for the call.
    let (sge, frame) = unsafe {
        let sge = &*wr.sg_list;
        (
            sge,
            std::slice::from_raw_parts(sge.addr as *const u8, sge.length as usize),
        )
    };
    let mut server = endpoint.server.lock().unwrap();
    server.requests += 1;
    if !server.proved {
        // The server answers the client's proof in the receive it posted.
        assert!(wr.wr_id == 1 && sge.length as usize == FRAME && server.proof_receive != 0);
        assert_eq!(server.proof_sends, 0, "the proof sends once");
        check_proof(endpoint, frame);
        if endpoint.proof == ProofFault::PostSendFailure {
            return libc::ENOSPC;
        }
        server.proof_sends += 1;
        answer_proof(endpoint, &mut server, frame);
        return 0;
    }
    if wr.wr_id != protocol::TLShareUplinkWorkID as u64 {
        // Write messages follow their WRITE frame's completed SEND, each at
        // its own length.
        assert!(server.write.is_some() && !server.uplink_pending);
        assert_eq!(
            sge.length as usize,
            message_bytes(&server, wr.wr_id & 0xffff_ffff),
            "the message's exact length"
        );
        if let Some(hold) = server.hold_send.take() {
            drop(server);
            hold.entered.signal();
            assert!(hold.release.wait(5.0), "the case released the SEND");
            return libc::EIO;
        }
        take_data(&mut server, wr.wr_id, frame);
        return 0;
    }
    let uplink = protocol::uplink(frame, checksum).expect("a valid uplink frame");
    // Sequence 1 follows the proof; a failed post still spent its sequence.
    assert_eq!(
        uplink.sequence,
        server.sequence + 1,
        "the uplink's sequence"
    );
    server.sequence = uplink.sequence;
    if server.fail_uplink != 0 {
        return std::mem::take(&mut server.fail_uplink);
    }
    server.frames += 1;
    serve_uplink(endpoint, &mut server, uplink);
    server.uplink_pending = true;
    0
}
fn completion(id: u64, opcode: u32, length: u32) -> ibv_wc {
    // SAFETY: an all-integer record, for which zero is valid.
    let mut wc: ibv_wc = unsafe { mem::zeroed() };
    wc.wr_id = id;
    wc.status = ibv::IBV_WC_SUCCESS;
    wc.opcode = opcode;
    wc.byte_len = length;
    wc
}
/// The case's answer to the write pass that just sent everything.
fn answer_write(server: &mut Server) -> Downlink {
    let flight = server.write.as_ref().expect("a WRITE in flight");
    let answer = server.answer.as_mut().expect("the case answers its writes");
    answer(&flight.request, &flight.extents, flight.sent, &flight.data)
}
/// One received frame's bytes: data from `request`'s message `sequence`, or
/// its refusal.
fn fill(server: &mut Server, request: u64, id: u64, slot: &mut [u8], first: bool) {
    let transaction = &server.transactions[&request];
    let sequence = id & 0xffff_ffff;
    let handle = transaction.handle;
    let (offset, payload) = transaction.message(sequence);
    assert_eq!(slot.len(), HEADER + payload, "the receive's exact length");
    slot.fill(0);
    if let Some((status, damage)) = transaction.refused {
        let named = if first && damage == Damage::Request {
            request ^ 1
        } else {
            request
        };
        protocol::encode_refusal(
            slot,
            named,
            sequence,
            offset,
            payload as u32,
            status,
            checksum,
        );
        if first && damage == Damage::Checksum {
            slot[size_of::<protocol::TLShareRefusalWire>() - 1] ^= 1;
        }
        return;
    }
    if let Some((lanes, lane)) = server.stripe {
        // This lane's offsets in the file's stripes.
        let (lanes, lane) = (u64::from(lanes), u64::from(lane));
        let mut filled = 0;
        while filled < payload {
            let position = offset + filled as u64;
            let within = position % STRIPE;
            let physical = (position / STRIPE * lanes + lane) * STRIPE + within;
            let count = (payload - filled).min((STRIPE - within) as usize);
            pattern(
                handle,
                physical,
                &mut slot[HEADER + filled..HEADER + filled + count],
            );
            filled += count;
        }
    }
    let ordinal = transaction.ordinal;
    put_u32(slot, 0, protocol::TLShareDataMagic as u32);
    put_u32(slot, 4, protocol::TLShareProtocolVersion as u32);
    put_u64(slot, 8, request);
    put_u64(slot, 16, sequence);
    put_u64(slot, 24, offset);
    put_u32(slot, 32, payload as u32);
    let (head, rest) = slot.split_at_mut(HEADER);
    seal(head, rest);
    if let Some(corrupt) = &mut server.corrupt
        && corrupt.read == ordinal
        && corrupt.sequence == sequence
        && corrupt.remaining > 0
    {
        slot[HEADER + payload / 2] ^= 0x80;
        corrupt.remaining -= 1;
    }
    server.produced += payload as u64;
}
unsafe extern "C" fn poll_cq(cq: *mut ibv_cq, limit: c_int, out: *mut ibv_wc) -> c_int {
    // SAFETY: the endpoint's completion queue.
    let endpoint = named(unsafe { (*cq).cq_context });
    // SAFETY: the endpoint's live records.
    let send = ptr::eq(cq, unsafe { &raw mut (*endpoint.records()).send });
    let mut server = endpoint.server.lock().unwrap();
    let write = |index: usize, wc: ibv_wc| {
        // SAFETY: the caller's array of `limit` records.
        unsafe { out.add(index).write(wc) };
    };
    if send {
        if server.proof_send_pending {
            server.proof_send_pending = false;
            let mut wc = completion(1, ibv::IBV_WC_SEND, 0);
            if endpoint.proof == ProofFault::FailedSend {
                wc.status = ibv::IBV_WC_WR_FLUSH_ERR;
            }
            write(0, wc);
            return 1;
        }
        if server.uplink_pending {
            server.uplink_pending = false;
            write(
                0,
                completion(protocol::TLShareUplinkWorkID as u64, ibv::IBV_WC_SEND, 0),
            );
            return 1;
        }
        let count = server.sends.len().min(limit as usize);
        for index in 0..count {
            let id = server.sends.pop_front().unwrap();
            write(index, completion(id, ibv::IBV_WC_SEND, 0));
        }
        return count as c_int;
    }
    if server.proof_receive_pending {
        match endpoint.proof {
            ProofFault::NoCompletion => {
                JUMPED.store(this_thread(), Ordering::SeqCst);
                return 0;
            }
            ProofFault::ClosedControl => return 0,
            _ => {}
        }
        server.proof_receive_pending = false;
        server.proved = true;
        let mut wc = completion(2, ibv::IBV_WC_RECV, FRAME as u32);
        match endpoint.proof {
            ProofFault::WrongReceiveOpcode => wc.opcode = ibv::IBV_WC_SEND,
            ProofFault::WrongReceiveId => wc.wr_id = 3,
            ProofFault::ShortReceive => wc.byte_len = FRAME as u32 - 1,
            _ => {}
        }
        write(0, wc);
        return 1;
    }
    if server.downlink != 0 && server.write.is_some() && server.sends.is_empty() {
        // The server answers a pass once all of its messages were sent.
        let answer = answer_write(&mut server);
        // SAFETY: the posted downlink receive's registered frame, which the
        // client lends the server until its completion.
        let frame = unsafe { &mut *(server.downlink as *mut [u8; CONTROL]) };
        protocol::encode_downlink(&answer, frame, checksum);
        if answer.kind == protocol::TLShareDownlinkFinal {
            server.write = None;
        } else if let Some(flight) = &mut server.write {
            flight.sent = 0;
        }
        server.downlink = 0;
        write(
            0,
            completion(
                protocol::TLShareDownlinkWorkID as u64,
                ibv::IBV_WC_RECV,
                CONTROL as u32,
            ),
        );
        return 1;
    }
    if !server.posted.is_empty()
        && let Some(hold) = server.hold_poll.take()
    {
        drop(server);
        hold.entered.signal();
        assert!(hold.release.wait(5.0), "the case released the poll");
        return -1;
    }
    if let Some((request, _)) = &server.held
        && server.posted.iter().any(|(id, ..)| id >> 32 == *request)
    {
        let (_, hold) = server.held.take().unwrap();
        drop(server);
        hold.entered.signal();
        assert!(hold.release.wait(5.0), "the case released the READ");
        server = endpoint.server.lock().unwrap();
    }
    let mut delivered = 0;
    while delivered < limit as usize {
        let Some(index) = server
            .posted
            .iter()
            .position(|(id, _, _)| server.transactions.contains_key(&(id >> 32)))
        else {
            break;
        };
        let (id, address, length) = server.posted.remove(index);
        let request = id >> 32;
        // SAFETY: the posted receive's registered slot, which the client
        // lends the server until its completion.
        let slot = unsafe { std::slice::from_raw_parts_mut(address as *mut u8, length as usize) };
        let first = id & 0xffff_ffff == 0;
        fill(&mut server, request, id, slot, first);
        server.delivered.push((id, address, length));
        write(delivered, completion(id, ibv::IBV_WC_RECV, length));
        delivered += 1;
        // A refusal fills the first group the client posted; nothing follows.
        if server.transactions[&request].refused.is_some()
            && !server.posted.iter().any(|(id, ..)| id >> 32 == request)
        {
            server.transactions.remove(&request);
        }
    }
    delivered as c_int
}
