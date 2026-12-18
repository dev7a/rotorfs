//! Made-up librdma for the queue pairs of the links the Agent's part of
//! this binary makes (agent.rs). This binary defines librdma's device list,
//! open, close, port and GID queries and resource calls, so the static
//! linker binds the core's calls to these and no case reaches a device. The
//! core posts and polls through its context's own ops, as the SDK's inline
//! calls do, so the functions below see each work request and each poll of a
//! link's thread: they serve the link's route proof, checking the Agent's
//! proof frame against the route, then the fixed-length cells of the one
//! folder the cases attach to the link, as the share server would: READs
//! with their window and retry ACKs, and WRITEs with their DATA cells,
//! window ACKs and FINAL. A READ names a file an endpoint serves and stays
//! within its lane-local size, or is refused as the server refuses it; a
//! BATCH is not served. No reader posts or polls: a lane's reader hands its
//! requests to the Agent through its port.
//!
//! The device holds the link to the cell rules. Every receive and every
//! SEND after the proof is one cell long, at most TLShareCellReceiveDepth
//! receives are posted and at most TLShareCellSendDepth SENDs in flight, and
//! the receives are topped up before each SEND is posted. A cell the server
//! sends lands in the link's oldest receive, and a SEND completes at once:
//! the server always has a receive for it. Each cell the link sends must
//! decode, carry the channel the share server's config named for the folder
//! (`attach`) and the link sequence after the last one's, zero its padding,
//! and be the one its request expects. A folder's write lane has a channel
//! of its own on the link (`attach_writer`): it carries the folder's WRITEs
//! and nothing else, its request IDs ascend apart from the read channel's,
//! and a READ may then be open beside a write.
//!
//! A case can refuse the next READ, with a refusal that is sound or
//! damaged, fill DATA cells from each file's pattern as one lane of a
//! stripe serves it, damage a cell after its checksum, hold the server's
//! answer to a READ, hold and then fail the post of a write's DATA cell,
//! and make every poll of a queue pair fail, as one in error does. Each
//! endpoint is a made-up device, armed on the thread that makes the link
//! (`arm_link`) for the next device list that thread reads; endpoints live
//! as long as the process. The device lists read are counted, and so are
//! the devices still open, which a case's end finds none of.
use crate::{
    big_endian::{put_u32, u32_at},
    hooks::Signal,
    peer::File,
    tcp::pattern,
};
use errno::{Errno, set_errno};
use rotorfs_core::{
    cell,
    ibv::{
        self, ibv_context, ibv_cq, ibv_device, ibv_gid, ibv_mr, ibv_pd, ibv_port_attr, ibv_qp,
        ibv_qp_attr, ibv_qp_init_attr, ibv_recv_wr, ibv_send_wr, ibv_wc,
    },
    protocol,
};
use std::sync::atomic::AtomicU32;
use std::{
    cell::{Cell, UnsafeCell},
    collections::{HashMap, VecDeque},
    ffi::{CString, c_char, c_int, c_uint, c_ulong, c_void},
    mem, ptr,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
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
/// A TCP data frame's checksum: the CRC-32 of its header without the
/// checksum, continued over its payload when the header flags it.
pub(crate) fn data_sum(header: &[u8], payload: &[u8]) -> u32 {
    let sum = continued(checksum(&header[..36]), &header[40..64]);
    if u32_at(header, 40) & protocol::TLShareDataPayloadChecked as u32 != 0 {
        continued(sum, payload)
    } else {
        sum
    }
}
/// Flags a TCP data header to check its payload and seals its checksum.
pub(crate) fn seal(header: &mut [u8], payload: &[u8]) {
    put_u32(header, 40, protocol::TLShareDataPayloadChecked as u32);
    let sum = data_sum(header, payload);
    put_u32(header, 36, sum);
}

/// A call a case holds: the call signals `entered` and waits for `release`.
#[derive(Default)]
pub(crate) struct Hold {
    pub(crate) entered: Signal,
    pub(crate) release: Signal,
}
/// How a refusal's FINAL is damaged: not at all, by naming another request,
/// or by a wrong header checksum.
#[derive(Clone, Copy, Debug, PartialEq)]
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
/// A READ the server serves: the range it asks for, which of the endpoint's
/// reads it is, from 1, and the pass the server sends with the retries it
/// took there.
struct Transaction {
    handle: u64,
    offset: u64,
    length: u64,
    ordinal: u32,
    pass: (u64, u64),
    retries: u32,
}
const PAYLOAD: u64 = protocol::TLShareCellPayloadBytes as u64;
/// The cells of a READ's window (24 MiB, 384 cells).
const READ_WINDOW: u64 =
    protocol::TLRangeWindowMessages as u64 * protocol::TLRangePayloadBytes as u64 / PAYLOAD;
/// The cells of a WRITE's window between two answers (12 MiB, 192 cells).
const WRITE_WINDOW: u64 =
    protocol::TLShareWindowMessages as u64 * protocol::TLSharePayloadBytes as u64 / PAYLOAD;
/// The cells of one cache bank, which the Agent checks together and retries
/// from.
const GROUP: u64 = protocol::TLRangeDepth as u64 * protocol::TLRangePayloadBytes as u64 / PAYLOAD;
/// The server's pass from cell `start`: up to a read window of cells.
fn window(start: u64, cells: u64) -> (u64, u64) {
    (start, start + (cells - start).min(READ_WINDOW))
}
impl Transaction {
    fn cells(&self) -> u64 {
        cell::cells(self.length)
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
/// A WRITE as its REQUEST cell names it: its request ID, the handle, the
/// ranges of its table and its data bytes.
#[derive(Clone, Copy)]
pub(crate) struct Write {
    pub(crate) request: u64,
    pub(crate) handle: u64,
    pub(crate) count: u32,
    pub(crate) length: u64,
}
/// A write's FINAL as a case's server answers it: whether it refuses the
/// write, and the response record, whose status the FINAL carries.
pub(crate) struct Final {
    pub(crate) refused: bool,
    pub(crate) response: [u8; RESPONSE],
}
/// A WRITE in flight: its REQUEST, the DATA cells it sent, the end of the
/// window it is in, whether that window is all in, and the bytes its cells
/// carried.
struct Flight {
    write: Write,
    /// It came on the write lane's channel, where its answers go.
    writer: bool,
    sent: u64,
    window: u64,
    answered: bool,
    data: Vec<u8>,
    /// The ranges its table named, once its first cell arrived.
    extents: Vec<protocol::WriteExtent>,
}
impl Flight {
    /// The table, then the data.
    fn cells(&self) -> u64 {
        1 + cell::cells(self.write.length)
    }
}
/// How the server answers a write once its last cell is in: from its
/// REQUEST, the ranges its table named, the cells it sent and the bytes they
/// carried. The device sends the window ACKs before it itself.
pub(crate) type Answer =
    Box<dyn FnMut(&Write, &[protocol::WriteExtent], u64, &[u8]) -> Final + Send>;
/// A cell the server has to send.
enum Out {
    /// DATA cell `sequence` of the READ `request`.
    Data { request: u64, sequence: u64 },
    /// A write's ACK, which asks for the cells from `next`, on the write
    /// lane's channel when `writer`.
    Ack {
        request: u64,
        next: u64,
        writer: bool,
    },
    /// A READ's refusal, or a write's end with its response, on the write
    /// lane's channel when `writer`.
    Final {
        request: u64,
        status: u32,
        refused: bool,
        response: Option<[u8; RESPONSE]>,
        damage: Damage,
        writer: bool,
    },
}
impl Out {
    /// Whether the cell is one of the READ `request`: its data or its
    /// refusal, on the folder's own channel.
    fn of_read(&self, request: u64) -> bool {
        matches!(
            self,
            Out::Data { request: of, .. } | Out::Final { request: of, writer: false, .. }
                if *of == request
        )
    }
}
/// What the server's side of the queue pair holds.
#[derive(Default)]
struct Server {
    proof_receive: usize,
    proof_send_pending: bool,
    proof_receive_pending: bool,
    proof_receives: u32,
    proof_sends: u32,
    proved: bool,
    /// The link's posted receives, oldest first: their work ID and address.
    receives: VecDeque<(u64, usize)>,
    /// The link's SENDs awaiting their completions, in posting order.
    sends: VecDeque<u64>,
    /// The link sequence of the last cell the link sent, and of the last
    /// one the server sent: 0 before the first, which is 1.
    link_received: u32,
    link_sent: u32,
    /// The highest request ID a REQUEST carried, on the folder's channel
    /// and on its write lane's.
    last_request: u64,
    last_writer_request: u64,
    /// The WRITEs taken on the write lane's channel.
    writer_writes: u32,
    /// The cells the server has to send, oldest first.
    outbox: VecDeque<Out>,
    transactions: HashMap<u64, Transaction>,
    write: Option<Flight>,
    answer: Option<Answer>,
    writes: u32,
    data_cells: u32,
    controls: u32,
    scheduled: u64,
    produced: u64,
    refuse: Option<(u32, Damage)>,
    hold_send: Option<Arc<Hold>>,
    /// The READ whose answer is held, the next one or the next at this
    /// offset, and the request it became.
    hold_read: Option<(Option<u64>, Arc<Hold>)>,
    held: Option<(u64, Arc<Hold>)>,
    /// The next READ is kept open, and the request it became: its cells
    /// wait while the link's thread goes on with every other cell.
    keep_read: Option<Arc<Hold>>,
    kept: Option<(u64, Arc<Hold>, bool)>,
    /// The next write's FINAL is kept back, and whether a poll found it
    /// due: the link's thread goes on with every other cell.
    keep_write: Option<(Arc<Hold>, bool)>,
    /// Every DATA cell the server delivered: the work ID and address of the
    /// receive it landed in, and its length.
    delivered: Vec<(u64, usize, u32)>,
    /// The READs taken, and the retry ACKs.
    reads: u32,
    retries: u32,
    /// What DATA cells carry: zeros, or the pattern of each handle's file
    /// at the offsets this lane serves among a stripe's lanes.
    stripe: Option<(u32, u32)>,
    /// A cell the server damages after its checksum: the read, the cell and
    /// how many deliveries more.
    corrupt: Option<Corruption>,
    /// The lane-local size of each file the endpoint serves, by handle.
    files: HashMap<u64, u64>,
    /// Every work request the link posted, receive or send.
    requests: u32,
}
/// A DATA cell the server spoils: cell `sequence` of the endpoint's read
/// `read`, for `remaining` deliveries.
#[derive(Clone, Copy)]
struct Corruption {
    read: u32,
    sequence: u64,
    remaining: u32,
}
impl Server {
    fn awaiting_ack(&self) -> bool {
        !self.transactions.is_empty()
    }
}
/// One made-up device and the link's endpoint created on it, for a route
/// whose server carries `server_gid`.
pub(crate) struct Endpoint {
    name: CString,
    gid: [u8; 16],
    server_gid: [u8; 16],
    records: UnsafeCell<Records>,
    server: Mutex<Server>,
    /// Device opens and closes.
    opened: AtomicUsize,
    closed: AtomicUsize,
    /// Signalled for each WRITE the server takes.
    pub(crate) written: Signal,
    /// The handles released, in release order: Q, M, S, R, P, C and L for
    /// the queue pair, memory region, completion queues, protection domain,
    /// context and list.
    trace: Mutex<String>,
    /// The channel every cell on the queue pair carries: the number the
    /// share server's config named for the folder attached to the link, 0
    /// before a case says.
    channel: AtomicU32,
    /// The channel of the folder's write lane, 0 for none: its cells are
    /// WRITEs and their DATA.
    writer: AtomicU32,
    /// The capacity the queue pair was created with, which the link asks
    /// for.
    capacity: Mutex<(u32, u32)>,
    /// Every poll of the queue pair fails, as one in error does.
    broken: AtomicBool,
}
// SAFETY: the records are written before the endpoint is shared and then only
// through librdma's calls, which the core serializes per handle; the server
// state has its own lock.
unsafe impl Sync for Endpoint {}
// SAFETY: as above.
unsafe impl Send for Endpoint {}
static ENDPOINTS: Mutex<Vec<&'static Endpoint>> = Mutex::new(Vec::new());
thread_local! {
    /// The endpoint whose device the next device list this thread reads
    /// holds.
    static ARMED: Cell<Option<&'static Endpoint>> = const { Cell::new(None) };
}
/// Device lists read, by any thread.
static LISTS: AtomicUsize = AtomicUsize::new(0);
/// How many device lists the core has read: one for each queue pair it set
/// out to create.
pub(crate) fn lists() -> usize {
    LISTS.load(Ordering::SeqCst)
}
/// How many made-up devices are open: each is a link's whose queue pair is
/// not destroyed.
pub(crate) fn open_devices() -> usize {
    let endpoints = ENDPOINTS.lock().unwrap();
    endpoints
        .iter()
        .filter(|endpoint| {
            endpoint.opened.load(Ordering::SeqCst) != endpoint.closed.load(Ordering::SeqCst)
        })
        .count()
}
/// A made-up device named `name` whose port carries `client`, on a route to
/// the server GID `server`, for the queue pair of a link the Agent's part
/// of this binary creates on this thread: the next device list the thread
/// reads holds the device. Endpoints live as long as the process.
pub(crate) fn arm_link(name: &[u8], client: [u8; 16], server: [u8; 16]) -> &'static Endpoint {
    // SAFETY: all-integer and pointer records, for which zero is valid.
    let records: Records = unsafe { mem::zeroed() };
    let endpoint: &'static Endpoint = Box::leak(Box::new(Endpoint {
        name: CString::new(name).unwrap(),
        gid: client,
        server_gid: server,
        records: UnsafeCell::new(records),
        server: Mutex::new(Server::default()),
        opened: AtomicUsize::new(0),
        closed: AtomicUsize::new(0),
        written: Signal::new(),
        trace: Mutex::new(String::new()),
        channel: AtomicU32::new(0),
        writer: AtomicU32::new(0),
        capacity: Mutex::new((0, 0)),
        broken: AtomicBool::new(false),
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
    ARMED.with(|armed| armed.set(Some(endpoint)));
    endpoint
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
    /// The cells on the queue pair carry `channel` from here: the number
    /// the share server's config names for the folder attached to the link.
    pub(crate) fn attach(&self, channel: u32) {
        self.channel.store(channel, Ordering::SeqCst);
    }
    /// The folder's write lane has `channel` on the link from here: the
    /// number the share server's config names for the write lane.
    pub(crate) fn attach_writer(&self, channel: u32) {
        self.writer.store(channel, Ordering::SeqCst);
    }
    /// The WRITEs the server took on the write lane's channel.
    pub(crate) fn writer_writes(&self) -> u32 {
        self.server.lock().unwrap().writer_writes
    }
    /// Every poll of the queue pair fails from here, as one in error does.
    pub(crate) fn fail_polls(&self) {
        self.broken.store(true, Ordering::SeqCst);
    }
    /// Device opens and closes.
    pub(crate) fn opens(&self) -> (usize, usize) {
        (
            self.opened.load(Ordering::SeqCst),
            self.closed.load(Ordering::SeqCst),
        )
    }
    /// The receives and SENDs the link posted for its route proof.
    pub(crate) fn proof_posts(&self) -> (u32, u32) {
        let server = self.server.lock().unwrap();
        (server.proof_receives, server.proof_sends)
    }
    /// The REQUEST and ACK cells the server took, and whether a READ awaits
    /// its closing ACK.
    pub(crate) fn controls(&self) -> u32 {
        self.server.lock().unwrap().controls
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
    /// The work requests the link posted on the endpoint's queue pair.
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
    /// DATA cells carry the pattern of each handle's file at the offsets
    /// lane `lane` of `lanes` serves, in place of zeros.
    pub(crate) fn serve_pattern(&self, lanes: u32, lane: u32) {
        self.server.lock().unwrap().stripe = Some((lanes, lane));
    }
    /// Cell `sequence` of this endpoint's `read`th READ, from 1, is damaged
    /// after its checksum on its next `times` deliveries.
    pub(crate) fn corrupt(&self, read: u32, sequence: u64, times: u32) {
        self.server.lock().unwrap().corrupt = Some(Corruption {
            read,
            sequence,
            remaining: times,
        });
    }
    /// Every DATA cell the server delivered, oldest first: the work ID of
    /// the receive it landed in, the address of its registered slot and its
    /// length.
    pub(crate) fn delivered(&self) -> Vec<(u64, usize, u32)> {
        self.server.lock().unwrap().delivered.clone()
    }
    /// The WRITEs and the writes' DATA cells the server took.
    pub(crate) fn writes(&self) -> (u32, u32) {
        let server = self.server.lock().unwrap();
        (server.writes, server.data_cells)
    }
    /// The next READ is refused with `status`: one FINAL in place of its
    /// first cell, damaged as `damage` says.
    pub(crate) fn refuse_next(&self, status: u32, damage: Damage) {
        self.server.lock().unwrap().refuse = Some((status, damage));
    }
    /// How the server answers the writes that follow, once each one's last
    /// cell is in; a case that writes says.
    pub(crate) fn answer_writes(
        &self,
        answer: impl FnMut(&Write, &[protocol::WriteExtent], u64, &[u8]) -> Final + Send + 'static,
    ) {
        self.server.lock().unwrap().answer = Some(Box::new(answer));
    }
    /// Holds the server's answer to the next READ, or to the next READ at
    /// `offset`: the link's first poll for the READ's first cell, its data
    /// or its refusal, waits for the case, and then delivers it.
    pub(crate) fn hold_read(&self, offset: Option<u64>) -> Arc<Hold> {
        let hold = Arc::new(Hold::default());
        self.server.lock().unwrap().hold_read = Some((offset, Arc::clone(&hold)));
        hold
    }
    /// Keeps the next READ open: its cells, data or refusal, wait until the
    /// case releases them, and the link's thread, which `hold_read` stops,
    /// goes on with every other cell meanwhile. `entered` says that a poll
    /// found the READ's first cell due.
    pub(crate) fn keep_read(&self) -> Arc<Hold> {
        let hold = Arc::new(Hold::default());
        self.server.lock().unwrap().keep_read = Some(Arc::clone(&hold));
        hold
    }
    /// Keeps the next write open: once its last cell is in, its FINAL waits
    /// until the case releases it, and the link's thread goes on with every
    /// other cell meanwhile. `entered` says that a poll found the FINAL due.
    pub(crate) fn keep_write(&self) -> Arc<Hold> {
        let hold = Arc::new(Hold::default());
        self.server.lock().unwrap().keep_write = Some((Arc::clone(&hold), false));
        hold
    }
    /// Holds the link's post of the next DATA cell of a write, which then
    /// fails with EIO: the link's failure.
    pub(crate) fn hold_send(&self) -> Arc<Hold> {
        let hold = Arc::new(Hold::default());
        self.server.lock().unwrap().hold_send = Some(Arc::clone(&hold));
        hold
    }
    /// A destructor's record: its trace entry.
    fn release(&self, entry: char) {
        self.trace.lock().unwrap().push(entry);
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
    LISTS.fetch_add(1, Ordering::SeqCst);
    let Some(endpoint) = ARMED.with(Cell::take) else {
        set_errno(Errno(libc::ENODEV));
        return ptr::null_mut();
    };
    // SAFETY: the caller's count and the armed endpoint's list, which lives
    // as long as the process.
    unsafe {
        *count = 1;
        (*endpoint.records()).list.as_mut_ptr()
    }
}
/// # Safety
/// ibv_free_device_list's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_free_device_list(list: *mut *mut ibv_device) {
    owning(list.cast()).release('L');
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
    owning(context.cast());
    // SAFETY: the caller's writable record.
    unsafe {
        (*attributes).state = ibv::IBV_PORT_ACTIVE;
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
    // SAFETY: the caller's writable GID.
    unsafe { (*gid).raw = endpoint.gid };
    0
}
/// # Safety
/// ibv_alloc_pd's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_alloc_pd(context: *mut ibv_context) -> *mut ibv_pd {
    let endpoint = owning(context.cast());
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
    // SAFETY: as above.
    let capacity = unsafe { &(*attributes).cap };
    *endpoint.capacity.lock().unwrap() = (capacity.max_send_wr, capacity.max_recv_wr);
    // SAFETY: the endpoint's live records.
    unsafe { &raw mut (*endpoint.records()).qp }
}
/// # Safety
/// ibv_destroy_qp's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_destroy_qp(qp: *mut ibv_qp) -> c_int {
    owning(qp.cast()).release('Q');
    0
}
/// A link asks for its queue pair's capacity, and has what it asked for.
///
/// # Safety
/// ibv_query_qp's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_query_qp(
    qp: *mut ibv_qp,
    _: *mut ibv_qp_attr,
    _: c_int,
    initial: *mut ibv_qp_init_attr,
) -> c_int {
    let endpoint = owning(qp.cast());
    let (send, receive) = *endpoint.capacity.lock().unwrap();
    // SAFETY: the caller's writable attributes.
    unsafe {
        (*initial).cap.max_send_wr = send;
        (*initial).cap.max_recv_wr = receive;
    }
    0
}
/// INIT, then the RTR and RTS moves toward the server's peer record.
///
/// # Safety
/// ibv_modify_qp's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_modify_qp(
    qp: *mut ibv_qp,
    attributes: *mut ibv_qp_attr,
    _: c_int,
) -> c_int {
    // SAFETY: the caller's readable attributes and the endpoint's queue pair.
    unsafe {
        let state = (*attributes).qp_state;
        assert_eq!(state, (*qp).state + 1, "each move from the state before");
        (*qp).state = state;
    }
    0
}

// MARK: The queue pair's ops

const FRAME: usize = protocol::TLRangeFrameBytes as usize;
const STRIPE: u64 = protocol::TLShareReadStripeBytes as u64;
const CELL: usize = protocol::TLShareCellBytes as usize;
const HEADER: usize = protocol::TLShareCellHeaderBytes as usize;
const RESPONSE: usize = size_of::<protocol::TLShareResponseWire>();
const RECEIVES: usize = protocol::TLShareCellReceiveDepth as usize;
const SENDS: usize = protocol::TLShareCellSendDepth as usize;
const CHECKED: u32 = protocol::TLShareCellPayloadChecked as u32;
const REFUSED: u32 = protocol::TLShareCellRefused as u32;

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
        server.proof_receives += 1;
        server.proof_receive = sge.addr as usize;
        return 0;
    }
    // A receive takes only a message of its own length, and every message
    // is a cell.
    assert_eq!(sge.length as usize, CELL, "a receive of one cell");
    assert!(
        server.receives.len() < RECEIVES,
        "no more receives than the depth"
    );
    assert!(
        server.receives.iter().all(|&(id, _)| id != wr.wr_id),
        "a slot has one receive"
    );
    server.receives.push_back((wr.wr_id, sge.addr as usize));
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
/// posted.
fn answer_proof(server: &mut Server, frame: &[u8]) {
    // SAFETY: the posted receive's registered frame, distinct from this one.
    let answer = unsafe { std::slice::from_raw_parts_mut(server.proof_receive as *mut u8, FRAME) };
    answer.copy_from_slice(frame);
    put_u32(answer, 8, protocol::TLShareRDMAProofServer as u32);
    server.proof_send_pending = true;
    server.proof_receive_pending = true;
}
/// Queues the DATA cells of `request`'s pass.
fn send_pass(server: &mut Server, request: u64) {
    let (start, end) = server.transactions[&request].pass;
    server
        .outbox
        .extend((start..end).map(|sequence| Out::Data { request, sequence }));
}
/// A REQUEST the client sent: a READ, which the server answers with its
/// first window or a refusal, or a WRITE, whose cells follow.
fn serve_request(
    endpoint: &Endpoint,
    server: &mut Server,
    id: u64,
    request: &cell::Request,
    writer: bool,
) {
    let last = if writer {
        &mut server.last_writer_request
    } else {
        &mut server.last_request
    };
    assert!(id > *last, "request IDs ascend");
    *last = id;
    let lanes = endpoint.writer.load(Ordering::SeqCst) != 0;
    match request.operation {
        protocol::TLShareCellOperationRead => {
            assert!(!writer, "a write lane serves no READ");
            assert!(
                server.write.as_ref().is_none_or(|flight| flight.writer),
                "no READ beside a write on its channel"
            );
            assert!(server.transactions.len() < 2, "at most two READs at a time");
            server.scheduled += request.length;
            if let Some(hold) = server.keep_read.take() {
                server.kept = Some((id, hold, false));
            }
            if server
                .hold_read
                .as_ref()
                .is_some_and(|(offset, _)| offset.is_none_or(|at| at == request.offset))
            {
                let (_, hold) = server.hold_read.take().unwrap();
                server.held = Some((id, hold));
            }
            // The server's preflight: a handle it serves, and a range within
            // the bytes this lane holds of the file.
            let preflight = match server.files.get(&request.handle) {
                None => Some(libc::EBADF as u32),
                Some(&size) if request.offset > size || request.length > size - request.offset => {
                    Some(libc::EIO as u32)
                }
                Some(_) => None,
            };
            let refused = server
                .refuse
                .take()
                .or(preflight.map(|status| (status, Damage::None)));
            server.reads += 1;
            if let Some((status, damage)) = refused {
                // A refusal is one FINAL, in place of the READ's first cell.
                server.outbox.push_back(Out::Final {
                    request: id,
                    status,
                    refused: true,
                    response: None,
                    damage,
                    writer: false,
                });
                return;
            }
            let ordinal = server.reads;
            server.transactions.insert(
                id,
                Transaction {
                    handle: request.handle,
                    offset: request.offset,
                    length: request.length,
                    ordinal,
                    pass: window(0, cell::cells(request.length)),
                    retries: 0,
                },
            );
            send_pass(server, id);
        }
        protocol::TLShareCellOperationWrite => {
            assert!(server.write.is_none(), "one write at a time");
            assert_eq!(writer, lanes, "a folder's writes are on its write lane");
            assert!(
                writer || !server.awaiting_ack(),
                "no read is open beside a write on its channel"
            );
            server.writes += 1;
            server.writer_writes += u32::from(writer);
            let write = Write {
                request: id,
                handle: request.handle,
                count: request.count,
                length: request.length,
            };
            let cells = 1 + cell::cells(write.length);
            server.write = Some(Flight {
                write,
                writer,
                sent: 0,
                // The first window carries the table too.
                window: cells.min(1 + WRITE_WINDOW),
                answered: true,
                data: vec![0; request.length as usize],
                extents: Vec::new(),
            });
            endpoint.written.signal();
        }
        operation => panic!("an unserved operation {operation}"),
    }
}
/// A READ's ACK: what the server's read takes, a success at the pass's end,
/// which asks for the next window or closes the READ, or a retry from
/// inside the pass while retries remain.
fn serve_ack(server: &mut Server, header: &cell::Header) {
    let request = header.request;
    let transaction = server
        .transactions
        .get_mut(&request)
        .expect("an ACK of a READ in flight");
    let cells = transaction.cells();
    let (start, end) = transaction.pass;
    assert!(
        !server
            .outbox
            .iter()
            .any(|out| matches!(out, Out::Data { request: of, .. } if *of == request)),
        "an ACK once its pass has landed"
    );
    if header.status == 0 {
        assert_eq!(header.sequence, end, "a window ACK at its pass's end");
        if end == cells {
            server.transactions.remove(&request);
            return;
        }
        transaction.pass = window(end, cells);
        transaction.retries = 0;
    } else {
        assert_eq!(header.status, libc::EBADMSG as u32, "a retry ACK");
        assert!(
            start <= header.sequence && header.sequence < end,
            "a retry from inside its pass"
        );
        assert!(
            u64::from(transaction.retries) < protocol::TLShareMaximumRetries as u64,
            "a retry the server still takes"
        );
        // The Agent checks a bank's cells at once and retries from the
        // first cell of the bank the server damaged.
        if let Some(corrupt) = server.corrupt
            && corrupt.read == transaction.ordinal
        {
            assert_eq!(
                header.sequence,
                corrupt.sequence / GROUP * GROUP,
                "the damaged cell's bank"
            );
        }
        transaction.retries += 1;
        transaction.pass = window(header.sequence, cells);
        server.retries += 1;
    }
    send_pass(server, request);
}
/// One DATA cell of the WRITE in flight, checked as the server's codec
/// would: the cell its sequence names, its table, whose ranges the flight
/// keeps, or data, copied into the write's bytes.
fn take_data(server: &mut Server, header: &cell::Header, payload: &[u8]) {
    let flight = server.write.as_mut().expect("a WRITE in flight");
    let write = flight.write;
    assert_eq!(header.request, write.request, "the cell's request");
    assert_eq!(header.sequence, flight.sent, "a write's cells in order");
    assert!(
        flight.sent < flight.window,
        "no cell past the window before its answer"
    );
    let place = cell::write_cell(write.count as usize, write.length, header.sequence);
    assert_eq!(
        place,
        Some((header.offset, header.payload)),
        "the cell's place"
    );
    assert!(header.intact(payload, checksum), "the cell's payload");
    if header.sequence == 0 {
        assert!(header.flags & CHECKED != 0, "a table is always checked");
        flight.extents = protocol::write_extents(payload, write.count as usize, write.length)
            .expect("a valid table");
    } else {
        let at = header.offset as usize;
        flight.data[at..at + payload.len()].copy_from_slice(payload);
    }
    flight.sent += 1;
    // The window's last cell is in: the server owes its answer.
    flight.answered = flight.sent != flight.window;
    server.data_cells += 1;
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
        server.proof_sends += 1;
        answer_proof(&mut server, frame);
        return 0;
    }
    // Every SEND is one cell, within the SEND depth, and the client tops
    // its receives up before it sends.
    assert_eq!(sge.length as usize, CELL, "a SEND of one cell");
    assert!(server.sends.len() < SENDS, "no more SENDs than the depth");
    assert_eq!(
        server.receives.len(),
        RECEIVES,
        "the receives are posted before a SEND"
    );
    let header = cell::Header::decode(frame, checksum).expect("a valid cell header");
    let channel = endpoint.channel.load(Ordering::SeqCst);
    let writer = endpoint.writer.load(Ordering::SeqCst);
    let writer = writer != 0 && header.channel == writer;
    assert!(
        writer || header.channel == channel,
        "the channel the config named"
    );
    let payload = &frame[HEADER..HEADER + header.payload as usize];
    assert!(
        frame[HEADER + payload.len()..]
            .iter()
            .all(|byte| *byte == 0),
        "a cell's padding is zero"
    );
    let request = (header.kind == protocol::TLShareCellKindRequest).then(|| {
        assert!(header.intact(payload, checksum), "the request record");
        cell::request(payload).expect("a valid request record")
    });
    // A post the case holds never reaches the server: the link ends there,
    // so the cell's link sequence is not spent.
    if header.kind == protocol::TLShareCellKindData
        && let Some(hold) = server.hold_send.take()
    {
        assert!(server.write.is_some(), "a DATA cell of a write");
        drop(server);
        hold.entered.signal();
        assert!(hold.release.wait(), "the case released the SEND");
        return libc::EIO;
    }
    // The first cell after the proof is cell 1.
    assert_eq!(
        header.link_sequence,
        server.link_received.wrapping_add(1),
        "the cell's link sequence"
    );
    server.link_received = header.link_sequence;
    match header.kind {
        protocol::TLShareCellKindRequest => {
            server.controls += 1;
            serve_request(
                endpoint,
                &mut server,
                header.request,
                &request.unwrap(),
                writer,
            );
        }
        protocol::TLShareCellKindAck => {
            assert!(!writer, "a write lane acknowledges nothing");
            server.controls += 1;
            serve_ack(&mut server, &header);
        }
        protocol::TLShareCellKindData => {
            let flight = server.write.as_ref().expect("a WRITE in flight");
            assert_eq!(writer, flight.writer, "a write's cells on its channel");
            take_data(&mut server, &header, payload);
        }
        protocol::TLShareCellKindCancel => {
            assert!(!writer, "a write lane cancels nothing here");
            server.controls += 1;
            let request = header.request;
            if server.transactions.remove(&request).is_some() {
                server
                    .outbox
                    .retain(|out| !matches!(out, Out::Data { request: of, .. } if *of == request));
                server.outbox.push_back(Out::Final {
                    request,
                    status: libc::ECANCELED as u32,
                    refused: false,
                    response: None,
                    damage: Damage::None,
                    writer: false,
                });
            }
        }
        kind => panic!("a cell of kind {kind} from the client"),
    }
    // The server has a receive for every cell: the SEND completes.
    server.sends.push_back(wr.wr_id);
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
/// Answers the write whose window is all in: its next window's ACK, or,
/// past its last cell, the case's FINAL.
fn answer_write(server: &mut Server) {
    let flight = server.write.as_mut().expect("a WRITE in flight");
    flight.answered = true;
    let (request, writer) = (flight.write.request, flight.writer);
    if flight.sent < flight.cells() {
        flight.window = (flight.window + WRITE_WINDOW).min(flight.cells());
        let next = flight.sent;
        server.outbox.push_back(Out::Ack {
            request,
            next,
            writer,
        });
        return;
    }
    let answer = server.answer.as_mut().expect("the case answers its writes");
    let last = answer(&flight.write, &flight.extents, flight.sent, &flight.data);
    server.write = None;
    server.outbox.push_back(Out::Final {
        request,
        status: u32_at(&last.response, 8),
        refused: last.refused,
        response: Some(last.response),
        damage: Damage::None,
        writer,
    });
}
/// The payload of DATA cell `sequence` of the READ `request`, into `payload`:
/// the cell's file offset.
fn fill(server: &Server, request: u64, sequence: u64, payload: &mut [u8]) -> u64 {
    let transaction = &server.transactions[&request];
    let (offset, bytes) = cell::read_cell(transaction.offset, transaction.length, sequence)
        .expect("a cell of the READ");
    assert_eq!(payload.len(), bytes as usize);
    if let Some((lanes, lane)) = server.stripe {
        // This lane's offsets in the file's stripes.
        let (lanes, lane) = (u64::from(lanes), u64::from(lane));
        let mut filled = 0;
        while filled < payload.len() {
            let position = offset + filled as u64;
            let within = position % STRIPE;
            let physical = (position / STRIPE * lanes + lane) * STRIPE + within;
            let count = (payload.len() - filled).min((STRIPE - within) as usize);
            pattern(
                transaction.handle,
                physical,
                &mut payload[filled..filled + count],
            );
            filled += count;
        }
    }
    offset
}
/// Writes the next cell the server sends into `slot`, a posted receive's
/// whole cell, on `channel`: its header sealed as the next cell of the
/// server's link, its payload and zero padding. Whether it is a DATA cell.
fn deliver(server: &mut Server, channel: u32, out: Out, slot: &mut [u8]) -> bool {
    slot.fill(0);
    let (head, body) = slot.split_at_mut(HEADER);
    let mut spoil = None;
    let mut wrong_sum = false;
    let header = match out {
        Out::Data { request, sequence } => {
            let transaction = &server.transactions[&request];
            let ordinal = transaction.ordinal;
            let (_, bytes) = cell::read_cell(transaction.offset, transaction.length, sequence)
                .expect("a cell of the READ");
            let payload = &mut body[..bytes as usize];
            let offset = fill(server, request, sequence, payload);
            server.produced += u64::from(bytes);
            if let Some(corrupt) = &mut server.corrupt
                && corrupt.read == ordinal
                && corrupt.sequence == sequence
                && corrupt.remaining > 0
            {
                corrupt.remaining -= 1;
                spoil = Some(bytes as usize / 2);
            }
            // The server checks every payload, as a sender may.
            cell::Header::data(channel, request, sequence, offset, payload, true, checksum)
        }
        Out::Ack { request, next, .. } => cell::Header {
            kind: protocol::TLShareCellKindAck,
            channel,
            request,
            sequence: next,
            ..cell::Header::default()
        },
        Out::Final {
            request,
            status,
            refused,
            response,
            damage,
            ..
        } => {
            let payload = response.as_ref().map_or(&[][..], |record| &record[..]);
            body[..payload.len()].copy_from_slice(payload);
            wrong_sum = damage == Damage::Checksum;
            let named = if damage == Damage::Request {
                request ^ 1
            } else {
                request
            };
            let sealed = cell::Header::data(channel, named, 0, 0, payload, false, checksum);
            cell::Header {
                kind: protocol::TLShareCellKindFinal,
                status,
                flags: sealed.flags | if refused { REFUSED } else { 0 },
                ..sealed
            }
        }
    };
    server.link_sent = server.link_sent.wrapping_add(1);
    header.seal(server.link_sent, head.try_into().unwrap(), checksum);
    if wrong_sum {
        head[HEADER - 1] ^= 1;
    }
    // Damage after the checksums: the payload's no longer holds.
    if let Some(at) = spoil {
        body[at] ^= 0x80;
    }
    header.kind == protocol::TLShareCellKindData
}
unsafe extern "C" fn poll_cq(cq: *mut ibv_cq, limit: c_int, out: *mut ibv_wc) -> c_int {
    // SAFETY: the endpoint's completion queue.
    let endpoint = named(unsafe { (*cq).cq_context });
    // SAFETY: the endpoint's live records.
    let send = ptr::eq(cq, unsafe { &raw mut (*endpoint.records()).send });
    if endpoint.broken.load(Ordering::SeqCst) {
        return -1;
    }
    let mut server = endpoint.server.lock().unwrap();
    let write = |index: usize, wc: ibv_wc| {
        // SAFETY: the caller's array of `limit` records.
        unsafe { out.add(index).write(wc) };
    };
    if send {
        if server.proof_send_pending {
            server.proof_send_pending = false;
            write(0, completion(1, ibv::IBV_WC_SEND, 0));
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
        server.proof_receive_pending = false;
        server.proved = true;
        write(0, completion(2, ibv::IBV_WC_RECV, FRAME as u32));
        return 1;
    }
    if let Some(flight) = server.write.as_ref().filter(|flight| !flight.answered) {
        // A write the case keeps open has its last cell in and no FINAL.
        let last = flight.sent == flight.cells();
        let kept = last
            && match server.keep_write.take() {
                Some((hold, entered)) if hold.release.pending() == 0 => {
                    if !entered {
                        hold.entered.signal();
                    }
                    server.keep_write = Some((hold, true));
                    true
                }
                _ => false,
            };
        if !kept {
            // The server answers a window once all of its cells are in.
            answer_write(&mut server);
        }
    }
    if let Some((request, _)) = &server.held
        && matches!(
            server.outbox.front(),
            Some(Out::Data { request: of, .. } | Out::Final { request: of, .. }) if of == request
        )
    {
        let (_, hold) = server.held.take().unwrap();
        drop(server);
        hold.entered.signal();
        assert!(hold.release.wait(), "the case released the READ");
        server = endpoint.server.lock().unwrap();
    }
    // The cells of a READ the case keeps open wait for its release.
    let kept = match server.kept.take() {
        Some((_, hold, _)) if hold.release.pending() != 0 => None,
        Some((request, hold, entered)) => {
            let due = server.outbox.iter().any(|out| out.of_read(request));
            if due && !entered {
                hold.entered.signal();
            }
            server.kept = Some((request, hold, entered || due));
            Some(request)
        }
        None => None,
    };
    // A cell lands in the oldest receive, whatever it is.
    let mut delivered = 0;
    while delivered < limit as usize {
        let next = server
            .outbox
            .iter()
            .position(|out| kept.is_none_or(|request| !out.of_read(request)));
        let Some(next) = next else {
            break;
        };
        let Some((id, address)) = server.receives.pop_front() else {
            break;
        };
        let out = server.outbox.remove(next).unwrap();
        // SAFETY: the posted receive's registered slot, a cell long, which
        // the client lends the server until its completion.
        let slot = unsafe { std::slice::from_raw_parts_mut(address as *mut u8, CELL) };
        // A write's answers go out on the channel its WRITE came on.
        let channel = match out {
            Out::Ack { writer: true, .. } | Out::Final { writer: true, .. } => &endpoint.writer,
            _ => &endpoint.channel,
        }
        .load(Ordering::SeqCst);
        if deliver(&mut server, channel, out, slot) {
            server.delivered.push((id, address, CELL as u32));
        }
        write(delivered, completion(id, ibv::IBV_WC_RECV, CELL as u32));
        delivered += 1;
    }
    delivered as c_int
}
