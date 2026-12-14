//! A share connection's reader: its session, worker, cache, control channels,
//! request sequencing and per-handle allocation accounting. The session's
//! monitor serializes each connection's operations; a short mutex protects the
//! shared ledger. The reader owns its identity, its broker client and its
//! names. What its native owner (Extension/RotorFSShareReader.swift) keeps is
//! listed on NativeIo: the RDMA route, the lane readers and telemetry events.
//! Failures cross to native code as plain values.
//!
//! An RDMA lane has no queue pair. It runs its cells through a port to the
//! Agent (cells/port.rs), which owns the queue pair of a link that every
//! folder to the same peer shares. The lane's credential names the region
//! the port maps, its handshake attaches a channel to the link, and the lane
//! hands whole requests to the Agent through the region and reads the cells
//! the Agent verified from the region's slab.
use crate::cells::port::Port;
use crate::{
    broker::{self, Credential, Grant},
    file_state::Object,
    protocol,
    protocol::Request,
    response::Response,
    session::Session,
};
use std::{
    cell::UnsafeCell,
    ffi::{CStr, CString, c_char, c_int, c_void},
    ptr, slice,
    sync::Mutex,
    sync::atomic::Ordering,
    sync::{Arc, PoisonError},
};
#[path = "reader_accounting.rs"]
mod accounting;
#[path = "reader_policy.rs"]
pub(crate) mod policy;
#[path = "reader_tcp.rs"]
mod tcp_read;
use accounting::{Accounting, Handle, Partial};

/// A refusal as plain values: an errno and its static text, or no text for
/// the server's own errno, which the native edge words itself.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Failure {
    pub(crate) code: c_int,
    pub(crate) message: Option<&'static CStr>,
}
impl Failure {
    pub(crate) const fn new(message: &'static CStr, code: c_int) -> Self {
        Self {
            code,
            message: Some(message),
        }
    }
    /// A refusal the server answered with its own errno.
    pub(crate) const fn server(code: c_int) -> Self {
        Self {
            code,
            message: None,
        }
    }
    fn refusal((code, message): broker::Refusal) -> Self {
        Self::new(message, code)
    }
}
/// A failure as native code reads it; code 0 for none, a null message for the
/// server's own errno.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct NativeFailure {
    pub(crate) code: c_int,
    pub(crate) message: *const c_char,
}
impl NativeFailure {
    pub(crate) const NONE: Self = Self {
        code: 0,
        message: ptr::null(),
    };
}
impl From<Failure> for NativeFailure {
    fn from(failure: Failure) -> Self {
        Self {
            code: failure.code,
            message: failure.message.map_or(ptr::null(), CStr::as_ptr),
        }
    }
}
/// Writes `result`'s failure to `output`, when there is one and an output.
///
/// # Safety
/// `output` is null or writable for one failure.
pub(crate) unsafe fn export(result: Result<(), Failure>, output: *mut NativeFailure) -> bool {
    match result {
        Ok(()) => true,
        Err(failure) => {
            if !output.is_null() {
                // SAFETY: the caller's contract.
                unsafe { output.write(failure.into()) };
            }
            false
        }
    }
}

/// Up to 32 bytes as given, and whether they were given at all.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Bytes {
    pub(crate) bytes: [u8; 32],
    pub(crate) length: usize,
    pub(crate) present: bool,
}
impl Bytes {
    pub(crate) const ABSENT: Self = Self {
        bytes: [0; 32],
        length: 0,
        present: false,
    };
    pub(crate) fn of(value: &[u8]) -> Self {
        let mut bytes = [0; 32];
        let length = value.len().min(bytes.len());
        bytes[..length].copy_from_slice(&value[..length]);
        Self {
            bytes,
            length: value.len(),
            present: true,
        }
    }
    /// The bytes as given, when they were and fit.
    fn value(&self) -> Option<&[u8]> {
        (self.present && self.length <= self.bytes.len()).then(|| &self.bytes[..self.length])
    }
}
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Text {
    pub(crate) bytes: *const u8,
    pub(crate) length: usize,
}
impl Text {
    /// # Safety
    /// Non-null bytes are readable for the length through `'a`.
    pub(crate) unsafe fn bytes<'a>(self) -> Option<&'a [u8]> {
        // SAFETY: the caller's contract.
        (!self.bytes.is_null()).then(|| unsafe { slice::from_raw_parts(self.bytes, self.length) })
    }
}
/// A device or share name, up to 64 bytes.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Name {
    bytes: [u8; 64],
    length: usize,
}
impl Name {
    fn of(value: &[u8]) -> Self {
        let mut bytes = [0; 64];
        let length = value.len().min(bytes.len());
        bytes[..length].copy_from_slice(&value[..length]);
        Self { bytes, length }
    }
    pub(crate) fn value(&self) -> &[u8] {
        &self.bytes[..self.length.min(self.bytes.len())]
    }
}
/// The region a lane shares with the Agent, as its credential names it: the
/// name of the region's shared memory object, terminated and zero padded,
/// its length in bytes, and the ID of the Agent's link. All zero for a
/// session that has no RDMA lane.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Shared {
    pub(crate) name: [u8; broker::TLConnectionBrokerRegionNameBytes as usize],
    pub(crate) bytes: u64,
    pub(crate) link: [u8; 16],
}
impl Shared {
    pub(crate) const NONE: Self = Self {
        name: [0; broker::TLConnectionBrokerRegionNameBytes as usize],
        bytes: 0,
        link: [0; 16],
    };
    fn of(credential: &Credential) -> Self {
        Self {
            name: credential.region_name,
            bytes: credential.region_bytes,
            link: credential.link,
        }
    }
    /// Whether there is a region.
    pub(crate) fn present(&self) -> bool {
        self.bytes != 0
    }
}
/// The RDMA route native holds for a reader: the device it asked for, empty
/// for none, the client and server GIDs, and the region the credential
/// named, which native keeps as it was handed over.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Route {
    pub(crate) device: Name,
    pub(crate) client: Bytes,
    pub(crate) server: Bytes,
    pub(crate) region: Shared,
}
impl Route {
    pub(crate) fn of(credential: &Credential) -> Self {
        let gid = |value: &[u8; 16]| {
            if credential.tcp {
                Bytes::ABSENT
            } else {
                Bytes::of(value)
            }
        };
        Self {
            device: Name::of(credential.device()),
            client: gid(&credential.client),
            server: gid(&credential.server),
            region: Shared::of(credential),
        }
    }
    /// Whether `credential` shares any part of this route.
    pub(crate) fn overlaps(&self, credential: &Credential) -> bool {
        let device = self.device.value();
        self.client.value() == Some(&credential.client[..])
            || self.server.value() == Some(&credential.server[..])
            || (!device.is_empty() && device == credential.device())
    }
    /// Whether `credential` names exactly this route.
    pub(crate) fn matches(&self, credential: &Credential) -> bool {
        self.device.value() == credential.device()
            && self.client.value() == Some(&credential.client[..])
            && self.server.value() == Some(&credential.server[..])
    }
}
/// The share a reader serves, as a credential must name it: its server's
/// spelling of the name, its trust and its identity.
pub(crate) struct Share<'a> {
    pub(crate) name: &'a [u8],
    pub(crate) trust: Option<[u8; 16]>,
    pub(crate) share: Option<[u8; 16]>,
}
impl Share<'_> {
    pub(crate) fn named_by(&self, credential: &Credential) -> bool {
        self.name == credential.name()
            && self.trust == Some(credential.trust)
            && self.share == Some(credential.share)
    }
}
/// A reader's identity and configuration as native code gives it.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Config {
    pub(crate) trust: [u8; 16],
    pub(crate) share: [u8; 16],
    pub(crate) connection: [u8; 16],
    pub(crate) parent_id: Bytes,
    pub(crate) parent_secret: Bytes,
    /// The broker socket's path and the container's broker root, as
    /// RotorFSBrokerPaths spells them; null bytes for a path that has none.
    pub(crate) broker_socket: Text,
    pub(crate) broker_root: Text,
    /// Where the reader creates its performance page, or null for none.
    pub(crate) telemetry: *const c_char,
    pub(crate) broker_pid: c_int,
    pub(crate) lanes: u32,
    pub(crate) lane: u32,
    pub(crate) trust_present: bool,
    pub(crate) share_present: bool,
    /// Whether the reader has a broker: a connection and a socket path.
    pub(crate) broker_present: bool,
    pub(crate) write: bool,
    pub(crate) tcp: bool,
    /// The reader is a write lane of its parent session: `lanes` counts the
    /// session's write lanes, and `lane` is its number among them, from 0.
    pub(crate) write_lane: bool,
}
/// A lane reader native made: its owner, +1, and its Rust reader.
#[repr(C)]
pub struct Child {
    pub(crate) native: *mut c_void,
    pub(crate) core: *mut Reader,
}
/// What the reader's native owner does for its Rust reader. Each may run
/// under the reader's monitor, and none enters this reader again: child
/// connects a new lane reader under that lane's own monitor, and release can
/// drop a lane reader's last reference, whose dealloc destroys the lane's core.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct NativeIo {
    pub(crate) release: unsafe extern "C" fn(*mut c_void),
    /// The RDMA route native holds, and its replacement by a resumed
    /// credential's.
    pub(crate) route: unsafe extern "C" fn(*mut c_void) -> Route,
    pub(crate) select: unsafe extern "C" fn(*mut c_void, *const Route),
    /// A connected lane reader for an admitted lane, from the lane's
    /// configuration and route; it consumes the descriptor. A null owner
    /// reports its failure.
    pub(crate) child: unsafe extern "C" fn(
        *mut c_void,
        *const Config,
        *const Route,
        c_int,
        *mut NativeFailure,
    ) -> Child,
    /// A telemetry event, its detail, fixed words and numbers the log
    /// carries public, and its text, free-form words the log carries
    /// private, or null for none.
    pub(crate) event: unsafe extern "C" fn(*const c_char, *const c_char, *const c_char),
}

#[repr(C)]
pub struct Counters {
    pub(crate) committed: u64,
    pub(crate) released: u64,
}
pub(crate) struct Lane {
    pub(crate) _native: Object,
    pub(crate) reader: *mut Reader,
}
// Membership publication holds the primary monitor and a short membership mutex.
// Immutable retained snapshots can be taken without the data operation monitor.
#[derive(Clone)]
pub(crate) struct Family {
    primary: *mut Reader,
    pub(crate) children: Arc<Vec<Lane>>,
    /// The session's write lanes, by number: write lane `n` is on the link
    /// of read lane `n`. None on a session that does not write, or that
    /// runs over TCP. They are no part of the read stripes, which
    /// `children` alone counts.
    pub(crate) writers: Arc<Vec<Lane>>,
}
impl Family {
    pub(crate) fn reader(&self, index: usize) -> *mut Reader {
        if index == 0 {
            self.primary
        } else {
            self.children[index - 1].reader
        }
    }
    /// Every lane of the family beside its primary: its read lanes, then
    /// its write lanes.
    pub(crate) fn lanes(&self) -> impl Iterator<Item = &Lane> {
        self.children.iter().chain(self.writers.iter())
    }
    /// Every reader of the family, its primary first.
    pub(crate) fn members(&self) -> impl Iterator<Item = *mut Reader> + '_ {
        std::iter::once(self.primary).chain(self.lanes().map(|lane| lane.reader))
    }
}
/// What a reader is: the share it serves, its own session secrets when it is
/// a lane, and how it first connected.
struct Identity {
    trust: Option<[u8; 16]>,
    share: Option<[u8; 16]>,
    parent_id: Bytes,
    parent_secret: Bytes,
    write: bool,
    tcp: bool,
    /// The reader is a write lane: it carries writes only, on the link of
    /// the read lane of its number.
    write_lane: bool,
}
/// The names a session publishes: the share's, as its server spelled it, the
/// transport's (an RDMA device, or authenticated TCP), the lanes' sockets
/// last requested, and the RDMA devices of the family last admitted with
/// the CLOCK_UPTIME_RAW time it was. A leaf lock: its holder calls nothing
/// but the link watcher's own leaf lock.
#[derive(Default)]
struct Names {
    share: Vec<u8>,
    device: Vec<u8>,
    lanes: Vec<Vec<u8>>,
    /// The write lanes' sockets last requested.
    writers: Vec<Vec<u8>>,
    links: Vec<Vec<u8>>,
    links_since: u64,
}
/// The volume that coordinates this reader's resumes: its native owner,
/// loaded weakly, and its core, which lives as long as that owner.
pub(crate) struct Coordinator {
    owner: crate::native::Weak,
    core: *const crate::volume::Core,
}
// SAFETY: the core is reached only through a loaded owner, which keeps it.
unsafe impl Send for Coordinator {}
pub struct Reader {
    pub(crate) native: *mut c_void,
    pub(crate) native_io: NativeIo,
    identity: Identity,
    pub(crate) broker: Option<broker::Client>,
    names: Mutex<Names>,
    coordinator: Mutex<Option<Coordinator>>,
    children: Mutex<Arc<Vec<Lane>>>,
    /// The session's write lanes, which only a primary has (`Family`).
    writers: Mutex<Arc<Vec<Lane>>>,
    pub(crate) telemetry: crate::telemetry::Slot,
    control: UnsafeCell<Option<Box<crate::control::Control>>>,
    pub(crate) metadata_control: crate::metadata_control::Channel,
    session: Box<Session>,
    worker: Arc<crate::worker::Worker>,
    /// Where the failed session's resume polls run, one at a time.
    pub(crate) resume: crate::dispatch::Queue,
    /// The native owner, which watch events and resume polls load and hold.
    pub(crate) owner: Arc<crate::native::Weak>,
    pub(crate) metadata: UnsafeCell<metadata::State>,
    write: UnsafeCell<write_operations::State>,
    copy: UnsafeCell<crate::cache::CopyView>,
    accounting: Accounting,
    read_history: Mutex<policy::History>,
    tcp_cache: UnsafeCell<tcp_read::Cache>,
    /// The lane's port to the Agent, which runs its cells: none before the
    /// first handshake of an RDMA lane, and for a session over TCP. A
    /// handshake replaces it (start_port) and cleanup drops it (end_port).
    /// An operation holds the port it began on.
    port: Mutex<Option<Arc<Port>>>,
}
impl Reader {
    pub(crate) unsafe fn restart(&self) {
        // SAFETY: resume holds the operation monitor and prior jobs are joined.
        unsafe {
            self.worker.restart();
            *self.copy.get() = crate::cache::CopyView::default();
            reader_reset(ptr::from_ref(self).cast_mut());
        }
    }

    pub(crate) unsafe fn has_control(&self) -> bool {
        // SAFETY: caller holds the operation monitor or an admitted worker lease.
        unsafe { (&*self.control.get()).is_some() }
    }
    /// The lane's port now.
    pub(crate) fn port(&self) -> Option<Arc<Port>> {
        self.port
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }
    /// Whether the lane lost its transport: its fence marks it lost. It is
    /// marked here, once the Agent says so in the port's region
    /// (Port::lost): the link retired, the Agent stopped serving the lane's
    /// channel for the extension's own doing, or the folder was detached. A
    /// channel the Agent closed for a fault of the server's is no loss: the
    /// session then ends with a terminal report. Any thread may ask.
    pub(crate) fn transport_lost(&self) -> bool {
        let fence = self.worker.fence();
        if self.port().is_some_and(|port| port.lost()) {
            fence.lose();
        }
        fence.lost()
    }
    /// Whether the lane's transport failed: its control's I/O failed or a
    /// wait saw the control end, or the lane lost its transport
    /// (transport_lost).
    pub(crate) unsafe fn transport_failed(&self) -> bool {
        if self.transport_lost() {
            return true;
        }
        // SAFETY: the owner excludes control replacement during this observation.
        unsafe {
            (&*self.control.get())
                .as_deref()
                .is_some_and(crate::control::Control::transport_failed)
        }
    }
    /// Whether the lane has a transport for its cells: a port.
    pub(crate) fn has_transport(&self) -> bool {
        self.port().is_some()
    }
    /// Watches the control channel: an event loads the native owner and,
    /// while it is alive, runs the watch's policy for this reader.
    pub(crate) unsafe fn start_watch(&self) -> Result<(), crate::watch::Failure> {
        let owner = Arc::clone(&self.owner);
        let target = Target(self);
        let readable: crate::watch::Readable = Arc::new(move |descriptor| {
            if let Some(_owner) = owner.load() {
                // SAFETY: the held owner keeps the reader alive; the event's
                // source keeps its duplicate open.
                let reader = unsafe { target.get() };
                // SAFETY: as above.
                unsafe { reader.watch().readable(reader.session(), descriptor) };
            }
        });
        // SAFETY: reader monitor excludes control replacement until start returns.
        // Only an immutable control borrow crosses the source's creation.
        unsafe {
            self.watch()
                .start((&*self.control.get()).as_deref(), readable)
        }
    }
    /// Watches the attached metadata control `control`, as start_watch does
    /// the data channel's.
    pub(crate) unsafe fn start_metadata_watch(
        &self,
        control: Option<&crate::control::Control>,
    ) -> Result<(), crate::watch::Failure> {
        let owner = Arc::clone(&self.owner);
        let target = Target(self);
        let readable: crate::watch::Readable = Arc::new(move |descriptor| {
            if let Some(_owner) = owner.load() {
                // SAFETY: the held owner keeps the reader alive; the event's
                // source keeps its duplicate open.
                unsafe { crate::metadata_control::readable(target.get(), descriptor) };
            }
        });
        // SAFETY: the caller holds the primary and metadata monitors.
        unsafe { self.metadata_control.watch.start(control, readable) }
    }
    pub(crate) fn watch(&self) -> &crate::watch::Watch {
        &self.worker.watch
    }
    pub(crate) fn worker(&self) -> &crate::worker::Worker {
        &self.worker
    }
    pub(crate) fn session(&self) -> &Session {
        &self.session
    }
    pub(crate) unsafe fn child_count(&self) -> usize {
        // The membership mutex protects this value-only snapshot.
        self.children.lock().unwrap().len()
    }
    /// Replaces the session's write lanes, as `publish_children` replaces
    /// its read lanes.
    pub(crate) unsafe fn publish_writers(&self, writers: Vec<Lane>) {
        // SAFETY: primary monitor held, as for `publish_children`: the
        // field's borrow ends before the old leases drop.
        #[allow(clippy::arc_with_non_send_sync)]
        let replacement = Arc::new(writers);
        let old = std::mem::replace(&mut *self.writers.lock().unwrap(), replacement);
        drop(old);
    }
    pub(crate) unsafe fn publish_children(&self, children: Vec<Lane>) {
        // SAFETY: primary monitor held. End field borrow before dropping leases,
        // because native final release can reenter Rust cleanup.
        // Native jobs cross an audited C executor boundary, not Rust Send/Sync.
        #[allow(clippy::arc_with_non_send_sync)]
        let replacement = Arc::new(children);
        // SAFETY: primary monitor still owns membership; drop occurs after swap.
        let old = std::mem::replace(&mut *self.children.lock().unwrap(), replacement);
        drop(old);
    }
    /// Whether `family` is this primary's current one: the same membership,
    /// which every cleanup and admission replaces.
    pub(crate) fn is_current(&self, family: &Family) -> bool {
        ptr::eq(family.primary, self)
            && Arc::ptr_eq(&family.children, &self.children.lock().unwrap())
    }
    /// How many write lanes the session has. Any thread may ask: the count
    /// changes under the reader's monitor, at admission and at cleanup.
    pub(crate) fn writer_count(&self) -> usize {
        self.writers.lock().unwrap().len()
    }
    pub(crate) unsafe fn family(&self) -> Family {
        Family {
            primary: ptr::from_ref(self).cast_mut(),
            // Membership mutex protects the clone; no native callback occurs.
            children: Arc::clone(&self.children.lock().unwrap()),
            writers: Arc::clone(&self.writers.lock().unwrap()),
        }
    }

    pub(crate) unsafe fn client(&self) -> crate::client::ClientContext {
        // SAFETY: operation monitor, or the admitted worker, excludes replacement
        // until this transaction returns. Invalidation can cancel the socket;
        // it cannot destroy the reader's allocation while the transaction runs.
        let control = unsafe { &*self.control.get() }
            .as_deref()
            .map_or(ptr::null(), ptr::from_ref);
        crate::client::ClientContext { control }
    }

    /// What this lane's operations borrow beside its port: the slab of
    /// `port`'s region, with the region's slots, or none, the worker's stop
    /// flag, the fixed control and the lane's fence. The lane has no queue
    /// pair: the Agent owns the one its cells travel on.
    ///
    /// # Safety
    /// The operation monitor, or the admitted worker, excludes replacement of
    /// the control until the operation using the context returns, and
    /// `port` is the lane's and outlives the context.
    pub(crate) unsafe fn verbs(&self, port: Option<&Port>) -> crate::verbs::Context {
        let (slab, bytes, slot) = port.map_or((ptr::null_mut(), 0, 0), |port| {
            let bytes = port.slots() as usize * port.slot_bytes();
            (port.slab(), bytes, port.slot_bytes() as u32)
        });
        crate::verbs::Context {
            native: ptr::null_mut(),
            send: ptr::null_mut(),
            receive: ptr::null_mut(),
            slab,
            data: bytes,
            slab_bytes: bytes,
            slot,
            // SAFETY: the worker's flag lives as long as the reader.
            stop: unsafe { crate::worker::stop_flag(Arc::as_ptr(&self.worker)) },
            // SAFETY: the caller's exclusion.
            control: unsafe { self.client() }.control,
            // SAFETY: the worker's fence lives as long as the reader.
            fence: unsafe { crate::worker::fence(Arc::as_ptr(&self.worker)) },
        }
    }
    /// Starts the lane on `port`, which its handshake mapped and whose
    /// region the Agent bound to the lane's channel. The cache drops the
    /// pool of the slab before it with every bank's table: the pool over
    /// the port's slab starts full. The port before this one, if cleanup
    /// left one, goes with its region.
    ///
    /// # Safety
    /// The caller holds the reader's monitor, the worker runs no job, and no
    /// copy reads a bank.
    pub(crate) unsafe fn start_port(&self, port: Port) {
        // SAFETY: the caller's exclusion; the condition serializes the cache.
        unsafe {
            self.worker.forget_pool();
            *self.copy.get() = crate::cache::CopyView::default();
        }
        let old = self
            .port
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .replace(Arc::new(port));
        drop(old);
    }
    /// Lets the lane's port go, once the worker joined: retires and latches
    /// closed any active kernel read-ahead hint on the port's region first
    /// (`Region::retire_advice`), then drops the pool over the port's slab
    /// with every bank's table; the region is unmapped when the last
    /// operation that began on the port has let go of it. A loss the Agent
    /// wrote in the region is kept in the lane's fence first.
    ///
    /// # Safety
    /// The caller holds the reader's monitor or owns the reader, the worker
    /// joined, and no copy reads a bank.
    pub(crate) unsafe fn end_port(&self) {
        let Some(port) = self.port() else {
            return;
        };
        port.region().retire_advice();
        self.transport_lost();
        // SAFETY: the caller's exclusion; the condition serializes the cache.
        unsafe {
            self.worker.forget_pool();
            *self.copy.get() = crate::cache::CopyView::default();
        }
        let old = self
            .port
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        drop(old);
    }

    fn storage(&self) -> Storage {
        Storage {
            session: ptr::from_ref(self.session.as_ref()).cast_mut(),
            worker: Arc::as_ptr(&self.worker).cast_mut(),
            metadata: self.metadata.get(),
            copy: self.copy.get(),
        }
    }

    /// The RDMA route native holds.
    pub(crate) fn route(&self) -> Route {
        // SAFETY: a leaf projection of the live native owner's fields.
        unsafe { (self.native_io.route)(self.native) }
    }
    /// The handshake input for this reader's next connection over its route.
    pub(crate) fn input(&self, write: bool, tcp: bool) -> crate::handshake::Input {
        let route = self.route();
        // SAFETY: the monitor excludes configuration changes during the copy.
        let state = unsafe { &*self.metadata.get() };
        crate::handshake::Input {
            trust: self.identity.trust.unwrap_or_default(),
            share: self.identity.share.unwrap_or_default(),
            client: route.client,
            server: route.server,
            parent_id: self.identity.parent_id,
            parent_secret: self.identity.parent_secret,
            count: state.lanes,
            index: state.lane,
            trust_present: self.identity.trust.is_some(),
            share_present: self.identity.share.is_some(),
            device_present: route.device.length != 0,
            // A TCP session shares nothing with the Agent, whatever the
            // route native kept names.
            region: if tcp { Shared::NONE } else { route.region },
            tcp,
            write,
            write_lane: self.identity.write_lane,
        }
    }
    /// Whether the reader is a write lane of its parent session. Its lane
    /// number counts among the write lanes, so number 0 is no primary.
    pub(crate) fn write_lane(&self) -> bool {
        self.identity.write_lane
    }
    /// Hands native the route `credential` names.
    pub(crate) fn select(&self, credential: &Credential) {
        let route = Route::of(credential);
        // SAFETY: a leaf store into the live native owner's fields.
        unsafe { (self.native_io.select)(self.native, &route) };
    }
    pub(crate) fn share_name(&self) -> Vec<u8> {
        self.names.lock().unwrap().share.clone()
    }
    pub(crate) fn set_share_name(&self, name: &[u8]) {
        name.clone_into(&mut self.names.lock().unwrap().share);
    }
    pub(crate) fn set_device_name(&self, name: &[u8]) {
        name.clone_into(&mut self.names.lock().unwrap().device);
    }
    pub(crate) fn device_name(&self) -> Vec<u8> {
        self.names.lock().unwrap().device.clone()
    }
    /// Records the RDMA devices a family just admitted runs over, this
    /// reader's first: the links a later loss is read against (lane_lost).
    pub(crate) fn record_links(&self, links: Vec<Vec<u8>>) {
        let mut names = self.names.lock().unwrap();
        names.links = links;
        names.links_since = crate::clock::nanoseconds(libc::CLOCK_UPTIME_RAW);
    }
    /// How many links the family last admitted runs over.
    pub(crate) fn link_count(&self) -> usize {
        self.names.lock().unwrap().links.len()
    }
    /// Whether one of the links the family last admitted lost its peer since
    /// then while another did not: a pulled cable, with a cable left to
    /// carry the folder. This process's link watcher noted each peer that
    /// ended, by its device: every lane's handshake started it
    /// (handshake.rs), since the watcher that fences the links is the
    /// Agent's, in another process. The record outlives the family's
    /// cleanup.
    pub(crate) fn lane_lost(&self) -> bool {
        let names = self.names.lock().unwrap();
        let lost = names
            .links
            .iter()
            .filter(|device| crate::link_watch::lost_since(device, names.links_since))
            .count();
        lost != 0 && lost < names.links.len()
    }
    /// The read lanes' broker sockets last asked for.
    pub(crate) fn lane_sockets(&self) -> Vec<Vec<u8>> {
        self.names.lock().unwrap().lanes.clone()
    }
    pub(crate) fn set_lane_sockets(&self, sockets: &[Vec<u8>]) {
        sockets.clone_into(&mut self.names.lock().unwrap().lanes);
    }
    /// The write lanes' broker sockets last asked for.
    pub(crate) fn writer_sockets(&self) -> Vec<Vec<u8>> {
        self.names.lock().unwrap().writers.clone()
    }
    pub(crate) fn set_writer_sockets(&self, sockets: &[Vec<u8>]) {
        sockets.clone_into(&mut self.names.lock().unwrap().writers);
    }
    pub(crate) fn trust(&self) -> Option<[u8; 16]> {
        self.identity.trust
    }
    pub(crate) fn share(&self) -> Option<[u8; 16]> {
        self.identity.share
    }
    /// The access and transport native asked for at creation.
    pub(crate) fn requested_write(&self) -> bool {
        self.identity.write
    }
    pub(crate) fn requested_tcp(&self) -> bool {
        self.identity.tcp
    }
    /// Whether `credential` names the share this reader serves.
    pub(crate) fn names_share(&self, credential: &Credential) -> bool {
        Share {
            name: &self.names.lock().unwrap().share,
            trust: self.identity.trust,
            share: self.identity.share,
        }
        .named_by(credential)
    }
    /// A telemetry event whose detail is `failure`'s errno and whose text is
    /// its text, or for the server's own errno the words the native edge
    /// gives an operation's.
    pub(crate) fn event(&self, event: &CStr, failure: Failure) {
        let worded;
        let text = match failure.message {
            Some(message) => message,
            None => {
                // SAFETY: strerror returns a terminated string, read here
                // before anything else can ask for one.
                let reason = unsafe { CStr::from_ptr(libc::strerror(failure.code)) };
                worded = CString::new(format!(
                    "share operation failed: {}",
                    reason.to_string_lossy()
                ))
                .unwrap_or_default();
                worded.as_c_str()
            }
        };
        let detail = CString::new(format!("errno={}", failure.code)).unwrap_or_default();
        // SAFETY: three terminated strings, borrowed for the call.
        unsafe { (self.native_io.event)(event.as_ptr(), detail.as_ptr(), text.as_ptr()) };
    }
    /// The resumed event, whose detail is the transport's name: an RDMA
    /// device's or authenticated_tcp.
    pub(crate) fn event_resumed(&self) {
        let device = self.names.lock().unwrap().device.clone();
        let detail = CString::new(device).unwrap_or_default();
        // SAFETY: two terminated strings, borrowed for the call.
        unsafe {
            (self.native_io.event)(
                c"share_session_resumed".as_ptr(),
                detail.as_ptr(),
                ptr::null(),
            )
        };
    }
    /// Tells the broker this primary's session ended for good. The report
    /// precedes cleanup, so the broker hears it before the relay ends.
    pub(crate) fn report_terminal(&self) {
        if let Some(broker) = &self.broker
            && let Err(refusal) = broker.terminal()
        {
            self.event(c"terminal_session_report_failed", Failure::refusal(refusal));
        }
    }
    /// Answers the session that resumed this connection with what became of
    /// the one credential it handed over: sent from the resume attempt
    /// itself, once, whichever way the rebind went, since the resuming
    /// session holds its ready until it arrives. A report that cannot be
    /// delivered is left at that; the broker's own bounded wait ends the
    /// resume.
    pub(crate) fn report_outcome(&self, outcome: u32) {
        if let Some(broker) = &self.broker
            && let Err(refusal) = broker.outcome(outcome)
        {
            self.event(c"resume_report_failed", Failure::refusal(refusal));
        }
    }
    /// Hands a granted credential to the volume that coordinates this
    /// reader's resumes, which runs the attempt where no filesystem operation
    /// can fall between the old session's handles and the new session; with
    /// no such volume, attempts it here.
    pub(crate) fn coordinate(&self, grant: Grant) {
        let volume = self
            .coordinator
            .lock()
            .unwrap()
            .as_ref()
            .and_then(|link| link.owner.load().map(|owner| (owner, link.core)));
        match volume {
            // SAFETY: the loaded owner keeps the volume's core alive.
            Some((_owner, core)) => unsafe { crate::volume::resume(core, grant) },
            None => self.session.attempt(grant),
        }
    }
    /// Makes the volume whose native owner is `owner` coordinate this
    /// reader's resumes.
    ///
    /// # Safety
    /// `owner` is a live Objective-C object that destroys `core` from its
    /// dealloc and allows weak references.
    pub(crate) unsafe fn coordinate_with(
        &self,
        owner: *mut c_void,
        core: *const crate::volume::Core,
    ) {
        let link = Coordinator {
            // SAFETY: the caller's contract.
            owner: unsafe { crate::native::Weak::new(owner) },
            core,
        };
        let old = self.coordinator.lock().unwrap().replace(link);
        drop(old);
    }
    /// Ends `core`'s coordination, if it still coordinates.
    pub(crate) fn stop_coordinating(&self, core: *const crate::volume::Core) {
        let old = {
            let mut link = self.coordinator.lock().unwrap();
            if link.as_ref().is_some_and(|link| ptr::eq(link.core, core)) {
                link.take()
            } else {
                None
            }
        };
        drop(old);
    }
}

/// The reader a watch event or resume poll reaches once it holds the native
/// owner.
struct Target(*const Reader);
// SAFETY: dereferenced only while the native owner is held, which keeps the
// reader alive; the reader's own monitors and conditions cover the access.
unsafe impl Send for Target {}
// SAFETY: as above.
unsafe impl Sync for Target {}
impl Target {
    /// # Safety
    /// The caller holds the native owner.
    unsafe fn get(&self) -> &Reader {
        // SAFETY: the caller's held owner keeps the reader alive.
        unsafe { &*self.0 }
    }
}

/// # Safety
/// `native` is the live Objective-C object that owns the reader and destroys
/// it from its dealloc; `config`'s bytes are readable for the call; the table
/// is valid and copied.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReaderCreate(
    native: *mut c_void,
    config: *const Config,
    native_io: *const NativeIo,
) -> *mut Reader {
    if config.is_null() || native_io.is_null() {
        return ptr::null_mut();
    }
    // SAFETY: the caller's readable configuration.
    let config = unsafe { &*config };
    // SAFETY: the caller's terminated page path, or null for none.
    let telemetry =
        (!config.telemetry.is_null()).then(|| unsafe { CStr::from_ptr(config.telemetry) });
    let broker = config.broker_present.then(|| broker::Client {
        connection: config.connection,
        // SAFETY: the caller's readable path bytes, copied.
        socket: unsafe { config.broker_socket.bytes() }.map(<[u8]>::to_vec),
        // SAFETY: as above.
        root: unsafe { config.broker_root.bytes() }.map(<[u8]>::to_vec),
        pid: config.broker_pid,
    });
    // The worker is created idle and submits nothing until its first read.
    let worker = crate::worker::create(native);
    let reader = Box::into_raw(Box::new(Reader {
        native,
        // SAFETY: validated immutable table, copied for the reader's lifetime.
        native_io: unsafe { *native_io },
        identity: Identity {
            trust: config.trust_present.then_some(config.trust),
            share: config.share_present.then_some(config.share),
            parent_id: config.parent_id,
            parent_secret: config.parent_secret,
            write: config.write,
            tcp: config.tcp,
            write_lane: config.write_lane,
        },
        broker,
        names: Mutex::default(),
        coordinator: Mutex::new(None),
        children: Mutex::new(Arc::default()),
        writers: Mutex::new(Arc::default()),
        telemetry: crate::telemetry::Slot::new(telemetry),
        control: UnsafeCell::new(None),
        metadata_control: crate::metadata_control::Channel::new(),
        session: Box::new(Session::new(config.write, Arc::clone(worker.fence()))),
        worker,
        resume: crate::dispatch::Queue::serial(c"com.dev7a.RotorFS.share-resume", None),
        // SAFETY: the caller's live native owner.
        owner: Arc::new(unsafe { crate::native::Weak::new(native) }),
        metadata: UnsafeCell::new(metadata::State {
            lanes: config.lanes,
            lane: config.lane,
            ..metadata::State::default()
        }),
        write: UnsafeCell::new(write_operations::State::default()),
        copy: UnsafeCell::new(crate::cache::CopyView::default()),
        accounting: Accounting::default(),
        read_history: Mutex::new(policy::History::default()),
        tcp_cache: UnsafeCell::new(tcp_read::Cache::default()),
        port: Mutex::new(None),
    }));
    // SAFETY: stable heap owner is not yet published; session borrows its owner
    // until final destruction and cannot independently outlive it.
    unsafe {
        (*reader).session.bind(reader);
        (*reader).worker.bind(reader);
    };
    reader
}
struct Storage {
    session: *mut Session,
    worker: *mut crate::worker::Worker,
    metadata: *mut metadata::State,
    copy: *mut crate::cache::CopyView,
}
#[repr(C)]
pub struct NativeStorage {
    session: *mut Session,
    metadata: *mut metadata::State,
}

core_layout! {
    RotorFSReaderFailure(NativeFailure): size 16, align 8 {
        code: 0,
        message: 8,
    }
    RotorFSReaderBytes(Bytes): size 48, align 8 {
        bytes: 0,
        length: 32,
        present: 40,
    }
    RotorFSReaderText(Text): size 16, align 8 {
        bytes: 0,
        length: 8,
    }
    RotorFSReaderName(Name): size 72, align 8 {
        bytes: 0,
        length: 64,
    }
    RotorFSReaderRegion(Shared): size 56, align 8 {
        name: 0,
        bytes: 32,
        link: 40,
    }
    RotorFSReaderRoute(Route): size 224, align 8 {
        device: 0,
        client: 72,
        server: 120,
        region: 168,
    }
    RotorFSReaderConfig(Config): size 208, align 8 {
        trust: 0,
        share: 16,
        connection: 32,
        parentID = parent_id: 48,
        parentSecret = parent_secret: 96,
        brokerSocket = broker_socket: 144,
        brokerRoot = broker_root: 160,
        telemetryPath = telemetry: 176,
        brokerPID = broker_pid: 184,
        laneCount = lanes: 188,
        laneIndex = lane: 192,
        trustPresent = trust_present: 196,
        sharePresent = share_present: 197,
        brokerPresent = broker_present: 198,
        write: 199,
        tcp: 200,
        writeLane = write_lane: 201,
    }
    RotorFSReaderChild(Child): size 16, align 8 {
        native: 0,
        core: 8,
    }
    RotorFSReaderNativeIO(NativeIo): size 40, align 8 {
        release: 0,
        route: 8,
        select: 16,
        child: 24,
        event: 32,
    }
    RotorFSReaderCounters(Counters): size 16, align 8 {
        committed: 0,
        released: 8,
    }
    RotorFSReaderStorage(NativeStorage): size 16, align 8 {
        session: 0,
        metadata: 8,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReaderBorrowStorage(owner: *mut Reader) -> NativeStorage {
    // SAFETY: retained owner; raw views remain valid until final destruction.
    // Session and worker mutate only through their own synchronization contracts.
    let owner = unsafe { &*owner };
    NativeStorage {
        session: ptr::from_ref(owner.session.as_ref()).cast_mut(),
        metadata: owner.metadata.get(),
    }
}
/// The connected share's name as its server spelled it, empty before the
/// handshake names it.
///
/// # Safety
/// `owner` is live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReaderShareName(owner: *const Reader) -> Name {
    // SAFETY: the caller's contract; a leaf lock.
    Name::of(&unsafe { &*owner }.names.lock().unwrap().share)
}
/// The transport's name: the RDMA device the lane's link is on, or
/// authenticated_tcp; empty before the handshake picks one.
///
/// # Safety
/// `owner` is live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReaderDeviceName(owner: *const Reader) -> Name {
    // SAFETY: the caller's contract; a leaf lock.
    Name::of(&unsafe { &*owner }.names.lock().unwrap().device)
}
/// Whether the server granted write access; false for a null reader.
///
/// # Safety
/// `owner` is null or live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReaderWritable(owner: *const Reader) -> bool {
    // SAFETY: the caller's contract; an atomic word.
    unsafe { owner.as_ref() }.is_some_and(|owner| {
        // SAFETY: the reader's own state record, read atomically.
        unsafe { (*owner.metadata.get()).writable.load(Ordering::Relaxed) }
    })
}
/// The mounted case behavior StatFS reported, zero before it did.
///
/// # Safety
/// As for RotorFSReaderWritable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReaderCaseFormat(owner: *const Reader) -> u32 {
    // SAFETY: the caller's contract; an atomic word.
    unsafe { owner.as_ref() }.map_or(0, |owner| {
        // SAFETY: the reader's own state record, read atomically.
        unsafe { (*owner.metadata.get()).case.load(Ordering::Relaxed) }
    })
}
pub(crate) unsafe fn reader_open_control(
    owner: *mut Reader,
    descriptor: c_int,
) -> *mut crate::control::Control {
    // SAFETY: the reader monitor is held; prior transactions and workers
    // have quiesced.
    let owner = unsafe { &*owner };
    // A negative descriptor transfers nothing and opens nothing.
    let Some(mut control) = crate::control::create(descriptor) else {
        return ptr::null_mut();
    };
    let pointer = ptr::from_mut(control.as_mut());
    // SAFETY: monitor serializes replacement. End the field borrow before
    // dropping the prior owner, whose shutdown/close perform native effects.
    let previous = unsafe { (*owner.control.get()).replace(control) };
    drop(previous);
    pointer
}
pub(crate) unsafe fn reader_destroy(owner: *mut Reader) {
    if !owner.is_null() {
        // SAFETY: unique owner; native caller has drained/joined all jobs.
        drop(unsafe { Box::from_raw(owner) });
    }
}
unsafe fn reader_reset(owner: *mut Reader) {
    // SAFETY: retained serialized reader, after worker quiescence.
    let owner = unsafe { &*owner };
    owner.read_history.lock().unwrap().reset();
    // SAFETY: monitor protects reset; lifetime counters survive reconnect.
    unsafe {
        *owner.tcp_cache.get() = tcp_read::Cache::default();
        owner.accounting.reset();
        (*owner.metadata.get()).active.store(0, Ordering::Relaxed);
        (*owner.metadata.get())
            .file_size
            .store(0, Ordering::Relaxed);
    }
}
unsafe fn reader_get_handle(owner: *const Reader, handle: u64) -> Handle {
    // SAFETY: retained reader, or null during partial initialization.
    match unsafe { owner.as_ref() } {
        // SAFETY: the ledger mutex protects this bounded value query.
        Some(owner) => unsafe { owner.accounting.get(handle) },
        None => Handle::default(),
    }
}
unsafe fn reader_remember(owner: *const Reader, handle: u64, size: u64, allocated: u64) {
    // SAFETY: retained reader; ledger mutex protects the value update.
    unsafe { (&*owner).accounting.remember(handle, size, allocated) };
}
unsafe fn reader_set_size(owner: *const Reader, handle: u64, size: u64) {
    // SAFETY: retained reader; ledger mutex protects the value update.
    unsafe { (&*owner).accounting.set_size(handle, size) };
}
unsafe fn reader_copy_size(source: *const Reader, destination: *const Reader, handle: u64) {
    // SAFETY: retained readers; each ledger owns its own bounded mutex scope.
    // The source value is copied before taking the destination lock.
    unsafe {
        (&*source)
            .accounting
            .copy_size(&(*destination).accounting, handle)
    };
}
unsafe fn reader_forget(owner: *const Reader, handle: u64) {
    // SAFETY: TCP metadata holds the primary operation monitor. RDMA metadata
    // may use its sibling and must not touch the primary's exclusive cache.
    if unsafe { (*(*owner).metadata.get()).tcp } {
        // SAFETY: the same monitor excludes synchronous TCP fills and copies.
        unsafe { (&mut *(*owner).tcp_cache.get()).forget(handle) };
    }
    // SAFETY: retained reader; ledger mutex protects the removal.
    unsafe { (&*owner).accounting.forget(handle) };
    // SAFETY: same retained owner; bounded history lock has no platform effects.
    unsafe { &*owner }
        .read_history
        .lock()
        .unwrap()
        .forget(handle);
}
unsafe fn reader_release_allocation(owner: *const Reader, before: u64, after: u64) {
    // SAFETY: retained reader; lifetime counters are atomic.
    unsafe { &*owner }.accounting.release(before, after);
}
pub(crate) unsafe fn reader_add_committed(owner: *const Reader, charge: u64) {
    // SAFETY: retained reader; lifetime counters are atomic.
    unsafe { &*owner }.accounting.add(charge);
}
/// The reader's committed write charge, read atomically: zero for a null
/// reader during partial initialization. Only the reader session tests call
/// it and RotorFSReaderReleased, through their own declarations; the volume
/// reads the counters from Rust.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReaderCommitted(owner: *const Reader) -> u64 {
    // SAFETY: retained reader, including null partial initialization.
    unsafe { owner.as_ref() }.map_or(0, |o| o.accounting.committed())
}
/// The reader's released write charge, as RotorFSReaderCommitted reads its
/// committed one.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReaderReleased(owner: *const Reader) -> u64 {
    // SAFETY: retained reader, including null partial initialization.
    unsafe { owner.as_ref() }.map_or(0, |o| o.accounting.released())
}
unsafe fn response(wire: *const u8) -> Response {
    // SAFETY: validated complete response; byte-aligned copy retains no borrow.
    Response(unsafe { ptr::read(wire.cast()) })
}
unsafe fn reader_charge(owner: *const Reader, handle: u64, wire: *const u8, fallback: u64) -> u64 {
    // SAFETY: serialized reader and validated complete response.
    unsafe {
        (&*owner)
            .accounting
            .charge(handle, &response(wire), fallback)
    }
}
unsafe fn reader_partial_write(
    owner: *const Reader,
    handle: u64,
    extents: &[protocol::WriteExtent],
    wire: *const u8,
    fallback: u64,
    parallel: bool,
) -> Partial {
    // SAFETY: serialized reader and validated complete response.
    unsafe {
        (&*owner)
            .accounting
            .partial(handle, extents, &response(wire), fallback, parallel)
    }
}
unsafe fn reader_reconcile_write(
    owner: *const Reader,
    handle: u64,
    before: Handle,
    wire: *const u8,
    fallback: u64,
) -> u64 {
    // SAFETY: all writes joined, monitor held and complete response validated.
    unsafe {
        (&*owner)
            .accounting
            .reconcile(handle, before, &response(wire), fallback)
    }
}

unsafe fn path<'a>(text: Text) -> Option<&'a [u8]> {
    if text.length > protocol::TLShareMaximumPathBytes as usize {
        return None;
    }
    if text.length == 0 {
        return Some(&[]);
    }
    if text.bytes.is_null() {
        return None;
    }
    // SAFETY: native caller retains initialized immutable text through request.
    let value = unsafe { slice::from_raw_parts(text.bytes, text.length) };
    (!value.contains(&0)).then_some(value)
}
/// A complete request transaction: the response and its payload, or why the
/// request did not complete.
unsafe fn request_scoped(
    owner: &Reader,
    request: Request,
    path_text: Text,
    second_text: Text,
    valid_paths: bool,
    scoped: bool,
    metadata_channel: bool,
) -> Result<(Response, Vec<u8>), Failure> {
    let session = owner.session();
    // The caller holds the reader monitor, or for the sibling the metadata
    // monitor.
    let ensure = || {
        if metadata_channel {
            session.ensure_metadata(request.operation)
        } else {
            session.ensure_locked(request.operation)
        }
    };
    ensure()?;
    if !scoped {
        // SAFETY: global callers exclude foreground work on every lane. Scoped
        // metadata already joined only the primary worker without a cache reset.
        unsafe { read_operations::drain(ptr::from_ref(owner).cast_mut()) };
    }
    // Drains can discover background failures; revalidate before transmit.
    ensure()?;
    // SAFETY: validate bounds/null before borrowing native immutable bytes.
    let paths = unsafe { path(path_text).zip(path(second_text)) };
    let Some((path, second)) = paths.filter(|_| valid_paths) else {
        return Err(Failure::new(c"invalid remote path", libc::EINVAL));
    };
    let id = if metadata_channel {
        owner.metadata_control.next()
    } else {
        owner.accounting.next()
    };
    let mut wire = crate::response::transfer_request(
        request.operation as u64,
        id,
        request.handle,
        request.offset,
        request.length,
    );
    wire[12..16].copy_from_slice(&request.flags.to_be_bytes());
    wire[32..40].copy_from_slice(&request.generation.to_be_bytes());
    wire[56..60].copy_from_slice(&request.mode.to_be_bytes());
    wire[60..64].copy_from_slice(&(path.len() as u32).to_be_bytes());
    wire[64..68].copy_from_slice(&(second.len() as u32).to_be_bytes());
    let mut payload = Vec::new();
    let mut response = Response([0; size_of::<protocol::TLShareResponseWire>()]);
    // SAFETY: metadata monitor pins binding; owned control lease also lets
    // cancellation interrupt a blocked transfer without waiting for that monitor.
    let metadata_control = if metadata_channel {
        // SAFETY: metadata transaction retains the reader and channel binding.
        unsafe { owner.metadata_control.control() }
    } else {
        None
    };
    let transfer = |bytes: *mut u8, length: usize, writing: bool| -> Result<(), c_int> {
        // SAFETY: each call supplies the actual live range; writing borrows
        // initialized immutable data, reading supplies exclusive writable data.
        let error = unsafe {
            (if metadata_channel {
                metadata_control.as_deref()
            } else {
                owner.client().control.as_ref()
            })
            .map_or(libc::EINVAL, |control| {
                control.transfer(bytes, length, writing, None)
            })
        };
        if error == 0 { Ok(()) } else { Err(error) }
    };
    let transaction = (|| -> Result<Result<(), c_int>, c_int> {
        transfer(wire.as_mut_ptr(), wire.len(), true)?;
        if !path.is_empty() {
            transfer(path.as_ptr().cast_mut(), path.len(), true)?;
        }
        if !second.is_empty() {
            transfer(second.as_ptr().cast_mut(), second.len(), true)?;
        }
        transfer(response.0.as_mut_ptr(), response.0.len(), false)?;
        if !response.valid(id)
            || response.u32(108) as u64 > protocol::TLShareMaximumDirectoryBytes as u64
        {
            return Err(libc::EPROTO);
        }
        if response.status() != 0 {
            return Ok(Err(response.status()));
        }
        let length = response.u32(108) as usize;
        if length > 0 {
            payload
                .try_reserve_exact(length)
                .map_err(|_| libc::ENOMEM)?;
            payload.resize(length, 0);
            transfer(payload.as_mut_ptr(), length, false)?;
        }
        Ok(Ok(()))
    })();
    match transaction {
        Ok(Ok(())) => {
            // The same monitor serializes generation publication.
            session.record_generation(response.u64(32));
            Ok((response, payload))
        }
        Ok(Err(status)) => Err(Failure::server(status)),
        Err(error) => {
            // No ledger borrow or live channel reference spans cleanup.
            if metadata_channel {
                session.defer_failure(true);
            } else {
                session.terminal_locked();
            }
            let operation = request.operation as u64;
            let ambiguous = (protocol::TLShareOperationCreateFile as u64
                ..=protocol::TLShareOperationTruncate as u64)
                .contains(&operation)
                || [
                    protocol::TLShareOperationWrite as u64,
                    protocol::TLShareOperationCreateSymlink as u64,
                    protocol::TLShareOperationOpen as u64,
                    protocol::TLShareOperationClose as u64,
                ]
                .contains(&operation);
            let message = if ambiguous {
                c"share operation state is ambiguous; the session is closed"
            } else {
                c"the fixed share transport ended; the connection will stop"
            };
            Err(Failure::new(
                message,
                if error == 0 { libc::EIO } else { error },
            ))
        }
    }
}

#[path = "reader_metadata.rs"]
pub(crate) mod metadata;

#[path = "reader_read.rs"]
pub(crate) mod read_operations;

#[path = "reader_write.rs"]
pub(crate) mod write_operations;

#[path = "reader_lifecycle.rs"]
mod lifecycle;

// The admitted worker owns streaming directly; no native forwarding call.
pub(crate) use read_operations::stream;
