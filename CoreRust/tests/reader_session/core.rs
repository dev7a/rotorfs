//! The reader core's C interface, the Objective-C object that owns each core
//! as the extension's reader does, and what native code does for a core.
use crate::{
    broker::broker,
    hooks::{CREATED, Queue},
    verbs::{self, Endpoint},
};
use rotorfs_core::protocol;
use rotorfs_core::protocol::Request;
use std::{
    ffi::{CStr, CString, c_char, c_int, c_void},
    ptr,
    sync::{
        Mutex, OnceLock,
        atomic::{AtomicPtr, AtomicU64, AtomicUsize, Ordering},
    },
};

/// `RotorFSReaderBytes`.
#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct Bytes {
    bytes: [u8; 32],
    length: usize,
    present: bool,
}
impl Bytes {
    pub(crate) const ABSENT: Self = Self {
        bytes: [0; 32],
        length: 0,
        present: false,
    };
    pub(crate) fn of(value: &[u8]) -> Self {
        let mut bytes = [0; 32];
        bytes[..value.len()].copy_from_slice(value);
        Self {
            bytes,
            length: value.len(),
            present: true,
        }
    }
    fn value(&self) -> Option<&[u8]> {
        self.present.then(|| &self.bytes[..self.length.min(32)])
    }
}
/// `RotorFSReaderText`.
#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct Text {
    bytes: *const u8,
    length: usize,
}
impl Text {
    pub(crate) fn of(value: &[u8]) -> Self {
        Self {
            bytes: value.as_ptr(),
            length: value.len(),
        }
    }
}
/// `RotorFSReaderName`.
#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct Name {
    bytes: [u8; 64],
    length: usize,
}
impl Name {
    pub(crate) fn of(value: &[u8]) -> Self {
        let mut bytes = [0; 64];
        bytes[..value.len()].copy_from_slice(value);
        Self {
            bytes,
            length: value.len(),
        }
    }
    pub(crate) fn value(&self) -> Vec<u8> {
        self.bytes[..self.length.min(64)].to_vec()
    }
}
/// `RotorFSReaderRoute`.
#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct Route {
    pub(crate) device: Name,
    pub(crate) client: Bytes,
    pub(crate) server: Bytes,
}
/// The made-up RDMA route the tests' readers select: device `rdma_test`
/// between the client GID 0x11… and the server GID 0x22….
pub(crate) const CLIENT_GID: [u8; 16] = [0x11; 16];
pub(crate) const SERVER_GID: [u8; 16] = [0x22; 16];
impl Route {
    pub(crate) fn tcp() -> Self {
        Self {
            device: Name::of(b""),
            client: Bytes::ABSENT,
            server: Bytes::ABSENT,
        }
    }
    pub(crate) fn rdma() -> Self {
        Self {
            device: Name::of(b"rdma_test"),
            client: Bytes::of(&CLIENT_GID),
            server: Bytes::of(&SERVER_GID),
        }
    }
}
/// `RotorFSReaderConfig`.
#[repr(C)]
pub(crate) struct Config {
    trust: [u8; 16],
    share: [u8; 16],
    connection: [u8; 16],
    parent_id: Bytes,
    parent_secret: Bytes,
    broker_socket: Text,
    broker_root: Text,
    telemetry: *const c_char,
    broker_pid: c_int,
    lanes: u32,
    lane: u32,
    trust_present: bool,
    share_present: bool,
    broker_present: bool,
    write: bool,
    tcp: bool,
}
/// `RotorFSReaderFailure`.
#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct Failure {
    code: c_int,
    message: *const c_char,
}
impl Failure {
    const NONE: Self = Self {
        code: 0,
        message: ptr::null(),
    };
    fn text(&self) -> String {
        self.message().unwrap_or_default()
    }
    /// The failure's static text, or None for the server's own errno.
    fn message(&self) -> Option<String> {
        (!self.message.is_null()).then(|| {
            // SAFETY: a failure's text is static and terminated.
            unsafe { CStr::from_ptr(self.message) }
                .to_string_lossy()
                .into_owned()
        })
    }
    /// The refusal this is, or None for none.
    fn refusal(&self) -> Option<Refusal> {
        (self.code != 0).then(|| (self.code, self.message()))
    }
}
/// `RotorFSReaderChild`.
#[repr(C)]
pub(crate) struct Child {
    native: *mut c_void,
    core: *mut c_void,
}
/// `RotorFSReaderNativeIO`.
#[repr(C)]
struct NativeIo {
    release: unsafe extern "C" fn(*mut c_void),
    route: unsafe extern "C" fn(*mut c_void) -> Route,
    select: unsafe extern "C" fn(*mut c_void, *const Route),
    device: unsafe extern "C" fn(*mut c_void) -> *const c_char,
    publish: unsafe extern "C" fn(*mut c_void, *const c_void),
    take: unsafe extern "C" fn(*mut c_void) -> *mut c_void,
    child: unsafe extern "C" fn(
        *mut c_void,
        *const Config,
        *const Route,
        c_int,
        *mut Failure,
    ) -> Child,
    event: unsafe extern "C" fn(*const c_char, *const c_char, *const c_char),
}
/// `RotorFSReaderStorage`.
#[repr(C)]
struct Storage {
    session: *mut c_void,
    _metadata: *mut c_void,
    transport: *mut *const c_void,
}
/// `RotorFSMetadataInput`.
#[repr(C)]
struct MetadataInput {
    request: Request,
    path: Text,
    second: Text,
    previous: u64,
    valid: bool,
    nonempty: bool,
    truncate_handle: bool,
    directory_attributes: bool,
}
/// `RotorFSReaderCounters`.
#[repr(C)]
struct Counters {
    committed: u64,
    released: u64,
}
/// `RotorFSMetadataResult`.
#[repr(C)]
struct MetadataResult {
    success: bool,
    failure: Failure,
    value: *mut c_void,
    handle: u64,
    generation: u64,
    total: u64,
    free: u64,
    block: u64,
    counters: Counters,
}
/// `RotorFSMetadataItem`.
#[repr(C)]
struct Item {
    wire: *const u8,
    name: *const u8,
    name_length: usize,
    named: bool,
}
/// `RotorFSReaderReadResult`.
#[repr(C)]
struct ReadOutcome {
    success: bool,
    failure: Failure,
}
impl From<ReadOutcome> for Result<(), (c_int, Option<String>)> {
    fn from(outcome: ReadOutcome) -> Self {
        if outcome.success {
            return Ok(());
        }
        Err(outcome.failure.refusal().unwrap_or((0, None)))
    }
}
/// What `RotorFSReaderWrite` returns: `reader_write.rs`'s `Outcome`.
#[repr(C)]
struct WriteOutcome {
    success: bool,
    has_charge: bool,
    has_written: bool,
    has_attributes: bool,
    charge: u64,
    written: usize,
    attributes: [u8; size_of::<protocol::TLShareResponseWire>()],
    failure: Failure,
}
/// A segment `RotorFSReaderWrite` takes: `client_write.rs`'s `Segment`.
#[repr(C)]
struct SegmentRecord {
    bytes: *const u8,
    length: usize,
}
const _: () = assert!(size_of::<WriteOutcome>() == 168);
const _: () = assert!(size_of::<Config>() == 208);
const _: () = assert!(size_of::<Route>() == 168);
const _: () = assert!(size_of::<NativeIo>() == 64);
const _: () = assert!(size_of::<Failure>() == 16);
const _: () = assert!(size_of::<Child>() == 16);
const _: () = assert!(size_of::<Storage>() == 24);
const _: () = assert!(size_of::<MetadataInput>() == 112);
const _: () = assert!(size_of::<MetadataResult>() == 88);
const _: () = assert!(size_of::<Item>() == 32);
const _: () = assert!(size_of::<ReadOutcome>() == 24);

unsafe extern "C" {
    fn RotorFSReaderCreate(
        native: *mut c_void,
        config: *const Config,
        native_io: *const NativeIo,
    ) -> *mut c_void;
    fn RotorFSReaderBorrowStorage(reader: *mut c_void) -> Storage;
    fn RotorFSReaderConnect(
        reader: *const c_void,
        descriptor: c_int,
        failure: *mut Failure,
    ) -> bool;
    fn RotorFSReaderMetadata(reader: *mut c_void, input: *const MetadataInput) -> MetadataResult;
    fn RotorFSMetadataProjectionKind(projection: *const c_void) -> u32;
    fn RotorFSMetadataProjectionCount(projection: *const c_void) -> usize;
    fn RotorFSMetadataProjectionItem(projection: *const c_void, index: usize) -> Item;
    fn RotorFSMetadataProjectionAttributes(projection: *const c_void) -> Item;
    fn RotorFSMetadataProjectionRelease(projection: *mut c_void);
    fn RotorFSReaderReadHandle(
        reader: *mut c_void,
        handle: u64,
        offset: u64,
        buffer: *mut u8,
        length: usize,
    ) -> ReadOutcome;
    fn RotorFSReaderInvalidate(reader: *mut c_void);
    fn RotorFSReaderAdmitLanes(
        reader: *const c_void,
        sockets: *const Text,
        count: usize,
        failure: *mut Failure,
    ) -> bool;
    fn RotorFSReaderWrite(
        reader: *mut c_void,
        segments: *const SegmentRecord,
        count: usize,
        handle: u64,
        extents: *const protocol::WriteExtent,
        ranges: usize,
        charged: u64,
        attributes: bool,
    ) -> WriteOutcome;
    fn RotorFSReaderDestroyCore(reader: *mut c_void);
    fn RotorFSRDMAOwnerView(owner: *const c_void) -> *const c_void;
    fn RotorFSSessionFailed(session: *const c_void) -> bool;
    fn RotorFSSessionGeneration(session: *const c_void) -> u64;
    fn RotorFSReaderShareName(reader: *const c_void) -> Name;
    fn RotorFSReaderDeviceName(reader: *const c_void) -> Name;
    fn RotorFSReaderWritable(reader: *const c_void) -> bool;
    fn RotorFSReaderCaseFormat(reader: *const c_void) -> u32;
    fn RotorFSReaderCommitted(reader: *const c_void) -> u64;
    fn RotorFSReaderReleased(reader: *const c_void) -> u64;
}

// MARK: The Objective-C owner

#[link(name = "objc")]
unsafe extern "C" {
    fn objc_getClass(name: *const c_char) -> *mut c_void;
    fn objc_allocateClassPair(
        superclass: *mut c_void,
        name: *const c_char,
        extra: usize,
    ) -> *mut c_void;
    fn objc_registerClassPair(class: *mut c_void);
    fn class_addMethod(
        class: *mut c_void,
        selector: *const c_void,
        implementation: unsafe extern "C" fn(*mut c_void, *const c_void),
        types: *const c_char,
    ) -> bool;
    fn class_addIvar(
        class: *mut c_void,
        name: *const c_char,
        size: usize,
        alignment: u8,
        types: *const c_char,
    ) -> bool;
    fn class_getInstanceVariable(class: *mut c_void, name: *const c_char) -> *mut c_void;
    fn ivar_getOffset(ivar: *mut c_void) -> isize;
    fn class_createInstance(class: *mut c_void, extra: usize) -> *mut c_void;
    fn object_dispose(object: *mut c_void) -> *mut c_void;
    fn sel_registerName(name: *const c_char) -> *const c_void;
    fn objc_retain(object: *mut c_void) -> *mut c_void;
    fn objc_release(object: *mut c_void);
    fn objc_initWeak(location: *mut *mut c_void, object: *mut c_void) -> *mut c_void;
    fn objc_loadWeakRetained(location: *mut *mut c_void) -> *mut c_void;
    fn objc_destroyWeak(location: *mut *mut c_void);
}

/// What a native owner holds for its core: the core, the RDMA route it was
/// asked for, the endpoint owner it was handed and the view slot it
/// publishes in, the queues its core created and the made-up device its
/// endpoint opened.
pub(crate) struct OwnerState {
    core: AtomicPtr<c_void>,
    route: Mutex<Route>,
    device: Mutex<CString>,
    rdma: AtomicPtr<c_void>,
    view: AtomicPtr<*const c_void>,
    queues: Mutex<Vec<(String, Queue)>>,
    endpoint: AtomicPtr<Endpoint>,
}
/// The owner class and the offset of its state pointer.
struct OwnerClass {
    class: *mut c_void,
    offset: isize,
}
// SAFETY: a registered class is immutable and process-wide.
unsafe impl Send for OwnerClass {}
// SAFETY: as above.
unsafe impl Sync for OwnerClass {}
static OWNER_CLASS: OnceLock<OwnerClass> = OnceLock::new();
/// Owners whose dealloc has run.
pub(crate) static DEALLOCATED: AtomicUsize = AtomicUsize::new(0);

fn owner_class() -> &'static OwnerClass {
    OWNER_CLASS.get_or_init(|| {
        // SAFETY: the runtime's class registration, once, before any
        // instance exists; every string is static and terminated.
        unsafe {
            let class = objc_allocateClassPair(
                objc_getClass(c"NSObject".as_ptr()),
                c"RotorFSTestReaderOwner".as_ptr(),
                0,
            );
            assert!(!class.is_null(), "the owner class registers");
            assert!(class_addIvar(
                class,
                c"state".as_ptr(),
                size_of::<*mut OwnerState>(),
                3,
                c"^v".as_ptr(),
            ));
            assert!(class_addMethod(
                class,
                sel_registerName(c"dealloc".as_ptr()),
                dealloc,
                c"v@:".as_ptr(),
            ));
            objc_registerClassPair(class);
            let offset = ivar_getOffset(class_getInstanceVariable(class, c"state".as_ptr()));
            OwnerClass { class, offset }
        }
    })
}
/// The state slot of `owner`, an instance of the owner class.
fn slot(owner: *mut c_void) -> *mut *mut OwnerState {
    // SAFETY: the ivar lies inside every instance of the class.
    unsafe { owner.cast::<u8>().offset(owner_class().offset).cast() }
}
/// The state of a live owner.
fn state<'a>(owner: *mut c_void) -> &'a OwnerState {
    // SAFETY: the slot holds a state from creation until dealloc frees it.
    unsafe { &**slot(owner) }
}
/// The owner's dealloc: destroys the core, as the extension's reader does,
/// then the owner.
unsafe extern "C" fn dealloc(owner: *mut c_void, _: *const c_void) {
    let core = state(owner).core.load(Ordering::Acquire);
    // SAFETY: the owner's dealloc is the core's only destroyer; its native
    // callbacks still find the state, which is freed after.
    unsafe {
        RotorFSReaderDestroyCore(core);
        drop(Box::from_raw(*slot(owner)));
        object_dispose(owner);
    }
    DEALLOCATED.fetch_add(1, Ordering::SeqCst);
}
/// A new owner with one reference and no core.
fn new_owner(route: Route) -> *mut c_void {
    let device = CString::new(route.device.value()).unwrap();
    let state = Box::new(OwnerState {
        core: AtomicPtr::new(ptr::null_mut()),
        route: Mutex::new(route),
        device: Mutex::new(device),
        rdma: AtomicPtr::new(ptr::null_mut()),
        view: AtomicPtr::new(ptr::null_mut()),
        queues: Mutex::new(Vec::new()),
        endpoint: AtomicPtr::new(ptr::null_mut()),
    });
    // SAFETY: the registered class; the new instance's slot takes the state.
    unsafe {
        let owner = class_createInstance(owner_class().class, 0);
        assert!(!owner.is_null());
        *slot(owner) = Box::into_raw(state);
        owner
    }
}
/// A weak reference to an owner, which never keeps it alive.
pub(crate) struct WeakOwner(Box<*mut c_void>);
// SAFETY: the runtime's weak functions are thread-safe on a slot that stays put.
unsafe impl Send for WeakOwner {}
// SAFETY: as above.
unsafe impl Sync for WeakOwner {}
impl WeakOwner {
    fn new(owner: *mut c_void) -> Self {
        let mut slot = Box::new(ptr::null_mut());
        // SAFETY: a fresh slot at a stable address and a live owner.
        unsafe { objc_initWeak(&mut *slot, owner) };
        Self(slot)
    }
    /// Whether the owner's dealloc has not begun.
    pub(crate) fn alive(&self) -> bool {
        let slot = ptr::from_ref(&*self.0).cast_mut();
        // SAFETY: the slot objc_initWeak initialized.
        let owner = unsafe { objc_loadWeakRetained(slot) };
        if owner.is_null() {
            return false;
        }
        // SAFETY: balances the retain the load took.
        unsafe { objc_release(owner) };
        true
    }
}
impl Drop for WeakOwner {
    fn drop(&mut self) {
        // SAFETY: the slot objc_initWeak initialized, destroyed once.
        unsafe { objc_destroyWeak(&mut *self.0) };
    }
}

// MARK: What native does for a core

unsafe extern "C" fn native_release(owner: *mut c_void) {
    // SAFETY: the core releases the +1 owner a child callback handed it.
    unsafe { objc_release(owner) };
}
unsafe extern "C" fn native_route(owner: *mut c_void) -> Route {
    *state(owner).route.lock().unwrap()
}
unsafe extern "C" fn native_select(owner: *mut c_void, route: *const Route) {
    // SAFETY: the core's readable route.
    let route = unsafe { *route };
    let state = state(owner);
    *state.route.lock().unwrap() = route;
    *state.device.lock().unwrap() = CString::new(route.device.value()).unwrap();
}
/// The requested device's name, whose made-up endpoint the core's next
/// device list on this thread opens.
unsafe extern "C" fn native_device(owner: *mut c_void) -> *const c_char {
    let state = state(owner);
    let route = *state.route.lock().unwrap();
    let gid = |bytes: Bytes| -> [u8; 16] { bytes.value().unwrap_or(&[0; 16]).try_into().unwrap() };
    let endpoint = verbs::arm(&route.device.value(), gid(route.client), gid(route.server));
    state
        .endpoint
        .store(ptr::from_ref(endpoint).cast_mut(), Ordering::SeqCst);
    // The reader's monitor excludes a select while the core uses the name.
    state.device.lock().unwrap().as_ptr()
}
unsafe extern "C" fn native_publish(owner: *mut c_void, setup: *const c_void) {
    // SAFETY: an endpoint setup's created record starts with its owner.
    let rdma = unsafe { *setup.cast::<*mut c_void>() };
    let state = state(owner);
    state.rdma.store(rdma, Ordering::SeqCst);
    // SAFETY: the core's transport slot, which lives as long as the core.
    unsafe { *state.view.load(Ordering::SeqCst) = RotorFSRDMAOwnerView(rdma) };
}
unsafe extern "C" fn native_take(owner: *mut c_void) -> *mut c_void {
    let state = state(owner);
    let view = state.view.load(Ordering::SeqCst);
    if !view.is_null() {
        // SAFETY: as above.
        unsafe { *view = ptr::null() };
    }
    state.rdma.swap(ptr::null_mut(), Ordering::SeqCst)
}
unsafe extern "C" fn native_child(
    _: *mut c_void,
    config: *const Config,
    route: *const Route,
    descriptor: c_int,
    failure: *mut Failure,
) -> Child {
    // SAFETY: the core's configuration and route, readable for the call.
    let (config, route) = unsafe { (&*config, *route) };
    let owner = new_owner(route);
    let core = create_core(owner, config);
    // SAFETY: a live core whose owner this call holds; the handshake consumes
    // the descriptor.
    if unsafe { RotorFSReaderConnect(core, descriptor, failure) } {
        CHILDREN.lock().unwrap().push(owner.expose_provenance());
        Child {
            native: owner,
            core,
        }
    } else {
        // SAFETY: the only reference; dealloc destroys the core.
        unsafe { objc_release(owner) };
        Child {
            native: ptr::null_mut(),
            core: ptr::null_mut(),
        }
    }
}
/// The lane readers native connected for an admission, newest last.
pub(crate) static CHILDREN: Mutex<Vec<usize>> = Mutex::new(Vec::new());
/// Every telemetry event a core logged, with its detail and its text, empty
/// for none.
pub(crate) static EVENTS: Mutex<Vec<(String, String, String)>> = Mutex::new(Vec::new());
unsafe extern "C" fn native_event(
    event: *const c_char,
    detail: *const c_char,
    text: *const c_char,
) {
    // SAFETY: terminated strings borrowed for the call, and a null text for
    // none.
    let (event, detail, text) = unsafe {
        (
            CStr::from_ptr(event),
            CStr::from_ptr(detail),
            (!text.is_null()).then(|| CStr::from_ptr(text)),
        )
    };
    EVENTS.lock().unwrap().push((
        event.to_string_lossy().into_owned(),
        detail.to_string_lossy().into_owned(),
        text.map_or_else(String::new, |text| text.to_string_lossy().into_owned()),
    ));
}
static NATIVE_IO: NativeIo = NativeIo {
    release: native_release,
    route: native_route,
    select: native_select,
    device: native_device,
    publish: native_publish,
    take: native_take,
    child: native_child,
    event: native_event,
};
/// The details and texts of the events named `name` logged since the last
/// clear.
pub(crate) fn events(name: &str) -> Vec<(String, String)> {
    EVENTS
        .lock()
        .unwrap()
        .iter()
        .filter(|(event, ..)| event == name)
        .map(|(_, detail, text)| (detail.clone(), text.clone()))
        .collect()
}
/// A failure event's detail and text: its errno and its words.
pub(crate) fn failure(code: libc::c_int, text: &str) -> (String, String) {
    (format!("errno={code}"), text.to_owned())
}

/// Creates `owner`'s core from `config`, keeping the queues it creates.
fn create_core(owner: *mut c_void, config: &Config) -> *mut c_void {
    CREATED.with(|created| created.borrow_mut().clear());
    // SAFETY: a live owner that destroys the core from its dealloc, a
    // readable configuration and static tables.
    let core = unsafe { RotorFSReaderCreate(owner, config, &NATIVE_IO) };
    assert!(!core.is_null());
    let state = state(owner);
    state.core.store(core, Ordering::Release);
    // SAFETY: the new core's storage.
    let storage = unsafe { RotorFSReaderBorrowStorage(core) };
    state.view.store(storage.transport, Ordering::SeqCst);
    *state.queues.lock().unwrap() = CREATED.with(|created| created.take());
    core
}

// MARK: Readers

/// A fresh identity, distinct within this process.
pub(crate) fn identity(tag: u8) -> [u8; 16] {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    let mut value = [tag; 16];
    value[8..].copy_from_slice(&NEXT.fetch_add(1, Ordering::Relaxed).to_be_bytes());
    value
}
/// What a reader is created with: its identity, access and transport, the
/// route native holds, and its place among `lanes` read lanes with its
/// primary's session as a lane's parent.
#[derive(Clone, Copy)]
pub(crate) struct Options {
    pub(crate) trust: [u8; 16],
    pub(crate) share: [u8; 16],
    pub(crate) connection: [u8; 16],
    pub(crate) write: bool,
    pub(crate) tcp: bool,
    pub(crate) route: Route,
    pub(crate) lanes: u32,
    pub(crate) lane: u32,
    pub(crate) parent_id: Bytes,
    pub(crate) parent_secret: Bytes,
}
impl Options {
    pub(crate) fn tcp(write: bool) -> Self {
        Self {
            trust: identity(b'T'),
            share: identity(b'S'),
            connection: identity(b'C'),
            write,
            tcp: true,
            route: Route::tcp(),
            lanes: 1,
            lane: 0,
            parent_id: Bytes::ABSENT,
            parent_secret: Bytes::ABSENT,
        }
    }
    pub(crate) fn rdma(write: bool) -> Self {
        Self {
            tcp: false,
            route: Route::rdma(),
            ..Self::tcp(write)
        }
    }
}
/// A primary reader and its native owner, which this value holds.
pub(crate) struct Reader {
    owner: *mut c_void,
    core: *mut c_void,
    session: *const c_void,
    /// The descriptor of its first control channel.
    pub(crate) control: c_int,
}
// SAFETY: the owner is a thread-safe Objective-C object and the core's entry
// points take their own monitor.
unsafe impl Send for Reader {}
// SAFETY: as above.
unsafe impl Sync for Reader {}
/// Why an operation failed: its errno and the core's text, if any.
pub(crate) type Refusal = (c_int, Option<String>);
impl Reader {
    /// A reader connected over `control`, which the call consumes.
    pub(crate) fn connect(options: Options, control: c_int) -> Result<Self, (c_int, String)> {
        Self::connect_with(options, control, None)
    }
    /// A reader connected over `control` that keeps its performance page at
    /// `telemetry`.
    pub(crate) fn connect_with(
        options: Options,
        control: c_int,
        telemetry: Option<&CStr>,
    ) -> Result<Self, (c_int, String)> {
        let broker = broker();
        let socket = broker.socket("BROKER");
        // SAFETY: getpid only reads this process's identity.
        let pid = unsafe { libc::getpid() };
        let config = Config {
            trust: options.trust,
            share: options.share,
            connection: options.connection,
            parent_id: options.parent_id,
            parent_secret: options.parent_secret,
            broker_socket: Text::of(&socket),
            broker_root: Text::of(&broker.root),
            telemetry: telemetry.map_or(ptr::null(), CStr::as_ptr),
            broker_pid: pid,
            lanes: options.lanes,
            lane: options.lane,
            trust_present: true,
            share_present: true,
            broker_present: true,
            write: options.write,
            tcp: options.tcp,
        };
        let owner = new_owner(options.route);
        let core = create_core(owner, &config);
        let mut failure = Failure::NONE;
        // SAFETY: a live core whose owner this call holds; the handshake
        // consumes the descriptor.
        if !unsafe { RotorFSReaderConnect(core, control, &mut failure) } {
            // SAFETY: the only reference; dealloc destroys the core.
            unsafe { objc_release(owner) };
            return Err((failure.code, failure.text()));
        }
        // SAFETY: the live core's storage.
        let session = unsafe { RotorFSReaderBorrowStorage(core) }.session;
        Ok(Self {
            owner,
            core,
            session,
            control,
        })
    }
    /// The newest lane reader an admission connected, which the value holds
    /// too.
    pub(crate) fn newest_lane() -> Self {
        let owner = ptr::with_exposed_provenance_mut::<c_void>(
            *CHILDREN.lock().unwrap().last().expect("an admitted lane"),
        );
        // SAFETY: a lane owner its primary's family holds, retained for this
        // value.
        unsafe { objc_retain(owner) };
        let core = state(owner).core.load(Ordering::Acquire);
        // SAFETY: the live core's storage.
        let session = unsafe { RotorFSReaderBorrowStorage(core) }.session;
        Self {
            owner,
            core,
            session,
            control: -1,
        }
    }
    pub(crate) fn failed(&self) -> bool {
        // SAFETY: the held owner keeps the session alive.
        unsafe { RotorFSSessionFailed(self.session) }
    }
    pub(crate) fn generation(&self) -> u64 {
        // SAFETY: as above.
        unsafe { RotorFSSessionGeneration(self.session) }
    }
    pub(crate) fn share_name(&self) -> Vec<u8> {
        // SAFETY: as above.
        unsafe { RotorFSReaderShareName(self.core) }.value()
    }
    pub(crate) fn device_name(&self) -> Vec<u8> {
        // SAFETY: as above.
        unsafe { RotorFSReaderDeviceName(self.core) }.value()
    }
    pub(crate) fn writable(&self) -> bool {
        // SAFETY: as above.
        unsafe { RotorFSReaderWritable(self.core) }
    }
    pub(crate) fn case_format(&self) -> u32 {
        // SAFETY: as above.
        unsafe { RotorFSReaderCaseFormat(self.core) }
    }
    /// The queue this reader's core created with `label`, retained.
    pub(crate) fn queue(&self, label: &str) -> Queue {
        state(self.owner)
            .queues
            .lock()
            .unwrap()
            .iter()
            .find(|(name, _)| name == label)
            .map(|(_, queue)| queue.clone())
            .unwrap_or_else(|| panic!("the reader created {label}"))
    }
    /// The made-up device its last endpoint opened.
    pub(crate) fn endpoint(&self) -> &'static Endpoint {
        let endpoint = state(self.owner).endpoint.load(Ordering::SeqCst);
        // SAFETY: endpoints are never freed.
        unsafe { endpoint.as_ref() }.expect("the reader opened an endpoint")
    }
    /// Whether native holds an RDMA owner, or its core a view of one.
    pub(crate) fn holds_transport(&self) -> bool {
        let state = state(self.owner);
        let view = state.view.load(Ordering::SeqCst);
        // SAFETY: the core's transport slot, which the held owner keeps.
        !state.rdma.load(Ordering::SeqCst).is_null() || !unsafe { *view }.is_null()
    }
    pub(crate) fn weak(&self) -> WeakOwner {
        WeakOwner::new(self.owner)
    }
    pub(crate) fn invalidate(&self) {
        // SAFETY: the held owner retains the core through the call.
        unsafe { RotorFSReaderInvalidate(self.core) };
    }
    /// Invalidates the reader and waits out a resume poll already past its
    /// checks, so no request of this reader reaches a later case's broker.
    pub(crate) fn quiesce(&self) {
        self.invalidate();
        self.queue(crate::hooks::RESUME_QUEUE).fence();
    }
    /// One metadata operation on `path` and `second`.
    pub(crate) fn metadata(&self, request: Request, path: &[u8], second: &[u8]) -> Metadata {
        self.operation(Operation {
            request,
            path,
            second,
            ..Operation::default()
        })
    }
    /// One metadata operation as `operation` describes it.
    pub(crate) fn operation(&self, operation: Operation<'_>) -> Metadata {
        let input = MetadataInput {
            request: operation.request,
            path: Text::of(operation.path),
            second: Text::of(operation.second),
            previous: operation.previous,
            valid: true,
            nonempty: !operation.path.is_empty(),
            truncate_handle: operation.truncate_handle,
            directory_attributes: operation.directory_attributes,
        };
        // SAFETY: the held owner retains the core; the paths live through the call.
        let result = unsafe { RotorFSReaderMetadata(self.core, &input) };
        let mut records = Vec::new();
        let mut names = Vec::new();
        let mut directory = None;
        let mut kind = 0;
        if !result.value.is_null() {
            // SAFETY: the projection the call handed over, released below;
            // each record and name it lends is read before then.
            unsafe {
                let record = |item: &Item| {
                    std::slice::from_raw_parts(
                        item.wire,
                        size_of::<protocol::TLShareResponseWire>(),
                    )
                    .to_vec()
                };
                kind = RotorFSMetadataProjectionKind(result.value);
                if kind != 3 {
                    for index in 0..RotorFSMetadataProjectionCount(result.value) {
                        let item = RotorFSMetadataProjectionItem(result.value, index);
                        if !item.wire.is_null() {
                            records.push(record(&item));
                            names.push(item.named.then(|| {
                                std::slice::from_raw_parts(item.name, item.name_length).to_vec()
                            }));
                        }
                    }
                }
                let attributes = RotorFSMetadataProjectionAttributes(result.value);
                if !attributes.wire.is_null() {
                    directory = Some(record(&attributes));
                }
                RotorFSMetadataProjectionRelease(result.value);
            }
        }
        Metadata {
            failure: (!result.success).then(|| (result.failure.code, result.failure.text())),
            kind,
            handle: result.handle,
            generation: result.generation,
            records,
            names,
            directory,
            total: result.total,
            free: result.free,
            block: result.block,
            committed: result.counters.committed,
            released: result.counters.released,
        }
    }
    /// The open file `handle`'s attributes.
    pub(crate) fn stat_handle(&self, handle: u64) -> Metadata {
        self.metadata(
            Request {
                operation: protocol::TLShareOperationStat,
                handle,
                ..Request::default()
            },
            b"",
            b"",
        )
    }
    pub(crate) fn close(&self, handle: u64) -> Metadata {
        self.metadata(
            Request {
                operation: protocol::TLShareOperationClose,
                handle,
                ..Request::default()
            },
            b"",
            b"",
        )
    }
    /// Truncates the open file `handle` to `size`, whose allocation the
    /// caller last saw as `previous`.
    pub(crate) fn truncate_handle(&self, handle: u64, size: u64, previous: u64) -> Metadata {
        self.operation(Operation {
            request: Request {
                operation: protocol::TLShareOperationTruncate,
                handle,
                length: size,
                ..Request::default()
            },
            previous,
            truncate_handle: true,
            ..Operation::default()
        })
    }
    /// Truncates the file at `path` to `size`, whose allocation the caller
    /// last saw as `previous`.
    pub(crate) fn truncate_path(&self, path: &[u8], size: u64, previous: u64) -> Metadata {
        self.operation(Operation {
            request: Request {
                operation: protocol::TLShareOperationTruncate,
                length: size,
                ..Request::default()
            },
            path,
            previous,
            ..Operation::default()
        })
    }
    /// Renames `source` to `destination`, replacing it.
    pub(crate) fn rename(&self, source: &[u8], destination: &[u8]) -> Metadata {
        self.metadata(
            Request {
                operation: protocol::TLShareOperationRename,
                flags: protocol::TLShareRequestFlagReplace as u32,
                ..Request::default()
            },
            source,
            destination,
        )
    }
    /// The sum of the growth every committed write charged.
    pub(crate) fn committed(&self) -> u64 {
        // SAFETY: the held owner retains the core.
        unsafe { RotorFSReaderCommitted(self.core) }
    }
    /// The sum of the allocation every truncate released.
    pub(crate) fn released(&self) -> u64 {
        // SAFETY: as above.
        unsafe { RotorFSReaderReleased(self.core) }
    }
    pub(crate) fn stat(&self, path: &[u8]) -> Metadata {
        self.metadata(
            Request {
                operation: protocol::TLShareOperationLookup,
                ..Request::default()
            },
            path,
            b"",
        )
    }
    pub(crate) fn statfs(&self) -> Metadata {
        self.metadata(
            Request {
                operation: protocol::TLShareOperationStatFS,
                ..Request::default()
            },
            b"",
            b"",
        )
    }
    pub(crate) fn open(&self, path: &[u8], write: bool) -> Metadata {
        let flags = protocol::TLShareRequestFlagOpenRead
            | if write {
                protocol::TLShareRequestFlagOpenWrite
            } else {
                0
            };
        self.metadata(
            Request {
                operation: protocol::TLShareOperationOpen,
                flags: flags as u32,
                ..Request::default()
            },
            path,
            b"",
        )
    }
    pub(crate) fn list(&self, path: &[u8], generation: u64) -> Metadata {
        self.metadata(
            Request {
                operation: protocol::TLShareOperationList,
                generation,
                ..Request::default()
            },
            path,
            b"",
        )
    }
    /// `length` bytes of the open file `handle` at `offset`.
    pub(crate) fn read(&self, handle: u64, offset: u64, length: usize) -> Result<Vec<u8>, Refusal> {
        let mut bytes = vec![0xa5; length];
        self.read_into(handle, offset, &mut bytes).map(|()| bytes)
    }
    /// Reads `bytes.len()` bytes of the open file `handle` at `offset` into
    /// `bytes`.
    pub(crate) fn read_into(
        &self,
        handle: u64,
        offset: u64,
        bytes: &mut [u8],
    ) -> Result<(), Refusal> {
        // SAFETY: the buffer is the call's, writable for its length.
        unsafe { self.read_raw(handle, offset, bytes.as_mut_ptr(), bytes.len()) }
    }
    /// Reads `length` bytes of the open file `handle` at `offset` into
    /// `buffer`, as native code hands them over.
    ///
    /// # Safety
    /// The call may write `length` bytes at `buffer` when the read succeeds.
    pub(crate) unsafe fn read_raw(
        &self,
        handle: u64,
        offset: u64,
        buffer: *mut u8,
        length: usize,
    ) -> Result<(), Refusal> {
        // SAFETY: the held owner retains the core; the caller lends the buffer.
        let outcome = unsafe { RotorFSReaderReadHandle(self.core, handle, offset, buffer, length) };
        outcome.into()
    }
    /// Admits the read lanes whose broker sockets are `sockets`.
    pub(crate) fn admit(&self, sockets: &[Vec<u8>]) -> Result<(), (c_int, String)> {
        let texts: Vec<Text> = sockets.iter().map(|socket| Text::of(socket)).collect();
        let mut failure = Failure::NONE;
        // SAFETY: the held owner retains the core; the paths live through the call.
        if unsafe { RotorFSReaderAdmitLanes(self.core, texts.as_ptr(), texts.len(), &mut failure) }
        {
            Ok(())
        } else {
            Err((failure.code, failure.text()))
        }
    }
    /// The last `count` lane readers admissions connected, in admission
    /// order, each held by its value.
    pub(crate) fn admitted(count: usize) -> Vec<Self> {
        let children = CHILDREN.lock().unwrap();
        children[children.len() - count..]
            .iter()
            .map(|&address| {
                let owner = ptr::with_exposed_provenance_mut::<c_void>(address);
                // SAFETY: a lane owner its primary's family holds, retained
                // for this value.
                unsafe { objc_retain(owner) };
                let core = state(owner).core.load(Ordering::Acquire);
                // SAFETY: the live core's storage.
                let session = unsafe { RotorFSReaderBorrowStorage(core) }.session;
                Self {
                    owner,
                    core,
                    session,
                    control: -1,
                }
            })
            .collect()
    }
    /// Writes the concatenation of `segments` to the open file `handle` at
    /// `offset`, charging `charged`, and asks for the attributes.
    /// A write of `segments` at `offset`: one range, or none when they hold
    /// no bytes.
    pub(crate) fn write(
        &self,
        handle: u64,
        offset: u64,
        segments: &[&[u8]],
        charged: u64,
    ) -> Written {
        let length = segments.iter().map(|segment| segment.len() as u64).sum();
        let ranges = if length == 0 {
            Vec::new()
        } else {
            vec![protocol::WriteExtent { offset, length }]
        };
        self.write_ranges(handle, &ranges, segments, charged)
    }
    /// A write of `segments` into the file ranges `ranges`, in order.
    pub(crate) fn write_ranges(
        &self,
        handle: u64,
        ranges: &[protocol::WriteExtent],
        segments: &[&[u8]],
        charged: u64,
    ) -> Written {
        let records: Vec<SegmentRecord> = segments
            .iter()
            .map(|segment| SegmentRecord {
                bytes: segment.as_ptr(),
                length: segment.len(),
            })
            .collect();
        // SAFETY: the held owner retains the core; the records and the
        // segments' bytes live through the call.
        let outcome = unsafe {
            RotorFSReaderWrite(
                self.core,
                records.as_ptr(),
                records.len(),
                handle,
                ranges.as_ptr(),
                ranges.len(),
                charged,
                true,
            )
        };
        Written {
            success: outcome.success,
            charge: outcome.has_charge.then_some(outcome.charge),
            written: outcome.has_written.then_some(outcome.written),
            attributes: outcome.has_attributes.then(|| outcome.attributes.to_vec()),
            error: outcome.failure.refusal(),
        }
    }
}
/// What a write returned: whether it succeeded, the growth it committed and
/// the bytes it reports written when it set them, the attributes and the
/// error it handed back.
pub(crate) struct Written {
    pub(crate) success: bool,
    pub(crate) charge: Option<u64>,
    pub(crate) written: Option<usize>,
    pub(crate) attributes: Option<Vec<u8>>,
    pub(crate) error: Option<Refusal>,
}
impl Drop for Reader {
    fn drop(&mut self) {
        // SAFETY: the reference this value holds.
        unsafe { objc_release(self.owner) };
    }
}
/// A metadata operation: its request, its paths, the allocation a truncate's
/// caller last saw, whether a truncate names an open handle, and whether the
/// listed directory's own attributes are wanted.
#[derive(Default)]
pub(crate) struct Operation<'a> {
    pub(crate) request: Request,
    pub(crate) path: &'a [u8],
    pub(crate) second: &'a [u8],
    pub(crate) previous: u64,
    pub(crate) truncate_handle: bool,
    pub(crate) directory_attributes: bool,
}
/// What a metadata operation returned: its failure, the kind of what it
/// produced (RotorFSMetadataProjectionKind, 0 for nothing), handle and
/// generation, each record with its name when it has one, the listed
/// directory's own attributes, and a StatFS's totals, allocation unit and
/// counters.
pub(crate) struct Metadata {
    pub(crate) failure: Option<(c_int, String)>,
    pub(crate) kind: u32,
    pub(crate) handle: u64,
    pub(crate) generation: u64,
    pub(crate) records: Vec<Vec<u8>>,
    pub(crate) names: Vec<Option<Vec<u8>>>,
    pub(crate) directory: Option<Vec<u8>>,
    pub(crate) total: u64,
    pub(crate) free: u64,
    pub(crate) block: u64,
    pub(crate) committed: u64,
    pub(crate) released: u64,
}
