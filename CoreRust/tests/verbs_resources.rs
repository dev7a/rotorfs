//! The RDMA resource owner over verbs this binary makes up: creation step by
//! step with the arguments each verbs call receives and the errno each failure
//! reports, release in dependency order with the buffers freed last,
//! destructors that fail and keep their group until a reap, and eight threads
//! retiring and reaping at once. The binary defines librdma's device and
//! resource calls, posix_memalign and free, so the static linker binds the
//! core's calls to these definitions and no case reaches a device.
//! posix_memalign and free forward to libSystem's through dlsym(RTLD_NEXT);
//! on the way they record each page-aligned buffer, fill it with a pattern
//! that is not zero, and note when it is freed, and posix_memalign fails one
//! of those buffers when a case asks it to. Retired groups are process-wide,
//! so the cases run in order, each ending with nothing retained and every
//! buffer freed.
use errno::{Errno, set_errno};
use rotorfs_core::protocol;
use std::{
    collections::HashMap,
    ffi::{CString, c_char, c_int, c_uint, c_void},
    mem, ptr,
    sync::{
        Barrier, Mutex,
        atomic::{AtomicBool, AtomicI32, AtomicU32, AtomicUsize, Ordering},
    },
    thread,
};

use rotorfs_core::ibv::{
    self, ibv_context, ibv_cq, ibv_device, ibv_gid, ibv_mr, ibv_pd, ibv_port_attr, ibv_qp,
    ibv_qp_attr, ibv_qp_init_attr,
};

unsafe extern "C" {
    fn RotorFSCreateEndpoint(config: *const Config) -> Setup;
    fn RotorFSDestroyRDMAOwner(owner: *mut c_void) -> Retirement;
    fn RotorFSReapRDMAResources() -> Retirement;
}
/// `RotorFSRDMARetirement`.
#[repr(C)]
struct Retirement {
    remaining: usize,
    error: c_int,
    stage: c_uint,
}
/// `RotorFSEndpointConfig`.
#[repr(C)]
#[derive(Clone, Copy)]
struct Config {
    name: *const c_char,
    gid: *const u8,
    slab_bytes: usize,
    data_bytes: usize,
    staging_bytes: usize,
    work_requests: u32,
    entries: u32,
    verify_capacity: bool,
}
/// `RotorFSRDMAResources`.
#[repr(C)]
#[derive(Clone, Copy)]
struct View {
    qp: *mut c_void,
    mr: *mut c_void,
    send: *mut c_void,
    receive: *mut c_void,
    pd: *mut c_void,
    context: *mut c_void,
    devices: *mut c_void,
    slab: *mut c_void,
    staging: *mut c_void,
    slab_bytes: usize,
    data_bytes: usize,
    staging_bytes: usize,
}
/// `RotorFSEndpointSetup`, with its created record's members inline.
#[repr(C)]
struct Setup {
    owner: *mut c_void,
    view: View,
    created_error: c_int,
    created_stage: c_uint,
    retained: usize,
    send_wr: u32,
    receive_wr: u32,
    peer: [u8; 36],
    name: *const c_char,
    error: c_int,
    stage: c_uint,
}
const _: () = assert!(size_of::<Config>() == 56);
const _: () = assert!(size_of::<Setup>() == 184);

/// The handles a group holds, in the order the owner releases them.
#[derive(Clone, Copy, PartialEq, Debug)]
enum Kind {
    Qp,
    Mr,
    Send,
    Receive,
    Pd,
    Context,
    List,
}
const RELEASE_ORDER: &str = "QMSRPCL";
/// The handles a destructor releases, by retirement stage from 1.
const DESTROYED: [Kind; 6] = [
    Kind::Qp,
    Kind::Mr,
    Kind::Send,
    Kind::Receive,
    Kind::Pd,
    Kind::Context,
];
impl Kind {
    fn letter(self) -> char {
        RELEASE_ORDER.as_bytes()[self as usize] as char
    }
}
/// A made-up record; its heap address is the handle the core receives.
enum Storage {
    Device(#[allow(dead_code)] Box<ibv_device>),
    List(#[allow(dead_code)] Box<[*mut ibv_device]>),
    Context(#[allow(dead_code)] Box<ibv_context>),
    Token(#[allow(dead_code)] Box<u64>),
    Qp(#[allow(dead_code)] Box<ibv_qp>),
}
struct Object {
    /// None for a device.
    kind: Option<Kind>,
    group: usize,
    device: usize,
    live: bool,
}
/// Everything one device list led to: the creation's handles, released or
/// not, and what their destructors saw.
#[derive(Default)]
struct Group {
    members: Vec<usize>,
    /// The handles released, in release order.
    trace: String,
    destroys: [u32; 7],
    /// This destructor fails `failures` more times with `code`.
    fail: Option<Kind>,
    failures: u32,
    code: c_int,
    queues: u32,
    slab: usize,
    /// The slots of the page-aligned buffers its creation allocated.
    buffers: Vec<usize>,
}
struct Device {
    name: CString,
    active: bool,
    gid: [u8; 16],
}
#[derive(Default)]
struct World {
    devices: Vec<Device>,
    storage: Vec<Storage>,
    objects: HashMap<usize, Object>,
    groups: Vec<Group>,
    /// The geometry the creation under test asks for.
    slab_bytes: usize,
    work_requests: u32,
    entries: u32,
    /// The creation step that fails, from 3 (PD) to 9 (INIT), and the errno
    /// it leaves or returns.
    fail_step: c_uint,
    fail_errno: c_int,
    /// The queue pair reports one work request short of the request on its
    /// send queue, on its receive queue.
    short_send: bool,
    short_receive: bool,
    /// The buffer slots a group has claimed, the rest awaiting the next.
    claimed: usize,
    /// The failure the next group's destructor is armed with.
    next_fail: Option<(Kind, u32, c_int)>,
    lists: u32,
    queries: u32,
    inits: u32,
}
// SAFETY: the raw pointers are addresses of records this binary owns; every
// access to them goes through the world's mutex.
unsafe impl Send for World {}
static WORLD: Mutex<Option<World>> = Mutex::new(None);
fn world<T>(f: impl FnOnce(&mut World) -> T) -> T {
    f(WORLD
        .lock()
        .expect("verbs world")
        .as_mut()
        .expect("a case's world"))
}
/// Page-aligned allocations since the case began, and the one that fails.
static PAGE_BUFFERS: AtomicU32 = AtomicU32::new(0);
static FAIL_BUFFER: AtomicU32 = AtomicU32::new(0);
static BUFFER_ERROR: AtomicI32 = AtomicI32::new(0);
/// The page-aligned buffers handed out since the last clear, by slot: each
/// one's address until it is freed, and whether it has been. Atomics, not a
/// lock, since free runs inside every other lock this binary takes.
const SLOTS: usize = 32;
static ALLOCATED: AtomicUsize = AtomicUsize::new(0);
static ADDRESSES: [AtomicUsize; SLOTS] = [const { AtomicUsize::new(0) }; SLOTS];
static FREED: [AtomicBool; SLOTS] = [const { AtomicBool::new(false) }; SLOTS];
/// Forgets every buffer slot; no buffer may be allocated meanwhile.
fn clear_buffers() {
    ALLOCATED.store(0, Ordering::SeqCst);
    for (address, freed) in ADDRESSES.iter().zip(&FREED) {
        address.store(0, Ordering::SeqCst);
        freed.store(false, Ordering::SeqCst);
    }
}
/// Every buffer handed out since the last clear has been freed.
fn buffers_freed() {
    let allocated = ALLOCATED.load(Ordering::SeqCst).min(SLOTS);
    for (slot, freed) in FREED[..allocated].iter().enumerate() {
        assert!(freed.load(Ordering::SeqCst), "buffer {slot} leaked");
    }
}
/// libSystem's definition of a function this binary also defines, resolved
/// once into `resolved`.
fn next_definition(name: &std::ffi::CStr, resolved: &AtomicUsize) -> usize {
    if resolved.load(Ordering::SeqCst) == 0 {
        // SAFETY: a terminated symbol name; RTLD_NEXT searches the images
        // loaded after this one, where libSystem defines it.
        let function = unsafe { libc::dlsym(libc::RTLD_NEXT, name.as_ptr()) };
        assert!(!function.is_null());
        resolved.store(function as usize, Ordering::SeqCst);
    }
    resolved.load(Ordering::SeqCst)
}

fn page() -> usize {
    // SAFETY: a query with no input.
    unsafe { libc::sysconf(libc::_SC_PAGESIZE) as usize }
}
static GID: [u8; 16] = [0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7];
/// GIDs no route carries: all zero, and multicast.
static ZERO_GID: [u8; 16] = [0; 16];
static MULTICAST_GID: [u8; 16] = [0xff; 16];
/// A world with one active device, rdma_en7, and nothing failing.
fn reset() {
    *WORLD.lock().unwrap() = Some(World {
        devices: vec![Device {
            name: CString::new("rdma_en7").unwrap(),
            active: true,
            gid: GID,
        }],
        ..World::default()
    });
    PAGE_BUFFERS.store(0, Ordering::SeqCst);
    FAIL_BUFFER.store(0, Ordering::SeqCst);
    clear_buffers();
}
impl World {
    fn object(&self, handle: *const c_void) -> &Object {
        self.objects
            .get(&(handle as usize))
            .expect("a handle this binary made")
    }
    /// A live handle of `kind`, and its group.
    fn live(&self, handle: *const c_void, kind: Kind) -> usize {
        let object = self.object(handle);
        assert_eq!(object.kind, Some(kind));
        assert!(object.live, "a live {kind:?}");
        object.group
    }
    fn add(&mut self, address: usize, kind: Option<Kind>, group: usize, device: usize) {
        self.objects.insert(
            address,
            Object {
                kind,
                group,
                device,
                live: true,
            },
        );
        self.groups[group].members.push(address);
    }
    fn token(&mut self, kind: Kind, group: usize) -> *mut c_void {
        let mut token = Box::new(0u64);
        let address = ptr::from_mut(token.as_mut()).cast::<c_void>();
        self.storage.push(Storage::Token(token));
        self.add(address as usize, Some(kind), group, 0);
        address
    }
    /// Whether creation step `step` fails; it leaves its errno when it does.
    fn fails(&self, step: c_uint) -> bool {
        if self.fail_step == step {
            set_errno(Errno(self.fail_errno));
        }
        self.fail_step == step
    }
    /// Whether the group's buffers, at least one, are all still allocated.
    fn holds_buffers(&self, group: usize) -> bool {
        let buffers = &self.groups[group].buffers;
        !buffers.is_empty()
            && buffers
                .iter()
                .all(|&slot| !FREED[slot].load(Ordering::SeqCst))
    }
    /// The destructor of `kind`: everything released before it in its
    /// group is gone, its buffers outlive every handle, and an armed failure
    /// keeps the handle.
    fn release(&mut self, handle: *const c_void, kind: Kind) -> c_int {
        let group = self.live(handle, kind);
        let g = &self.groups[group];
        for member in &g.members {
            let other = &self.objects[member];
            // A context passed over in selection may outlive the list.
            if let Some(earlier) = other.kind.filter(|k| (*k as usize) < kind as usize)
                && other.live
                && !(kind == Kind::List && earlier == Kind::Context)
            {
                panic!("{kind:?} released before {earlier:?}");
            }
        }
        for &slot in &g.buffers {
            assert!(
                !FREED[slot].load(Ordering::SeqCst),
                "a buffer freed before {kind:?}"
            );
        }
        let g = &mut self.groups[group];
        g.destroys[kind as usize] += 1;
        if g.fail == Some(kind) && g.failures > 0 {
            g.failures -= 1;
            return g.code;
        }
        g.trace.push(kind.letter());
        self.objects.get_mut(&(handle as usize)).unwrap().live = false;
        0
    }
}

/// libSystem's posix_memalign, except for a page-aligned buffer a case
/// fails. Each page-aligned buffer gets a slot and is filled with a pattern
/// that is not zero, so a buffer that creation leaves unzeroed fails the
/// cases that read it.
///
/// # Safety
/// posix_memalign's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn posix_memalign(out: *mut *mut c_void, alignment: usize, size: usize) -> c_int {
    static SYSTEM: AtomicUsize = AtomicUsize::new(0);
    let tracked = alignment == page();
    if tracked {
        let index = PAGE_BUFFERS.fetch_add(1, Ordering::SeqCst) + 1;
        if index == FAIL_BUFFER.load(Ordering::SeqCst) {
            return BUFFER_ERROR.load(Ordering::SeqCst);
        }
    }
    // SAFETY: libSystem's posix_memalign has this signature.
    let system: unsafe extern "C" fn(*mut *mut c_void, usize, usize) -> c_int =
        unsafe { mem::transmute(next_definition(c"posix_memalign", &SYSTEM)) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    let error = unsafe { system(out, alignment, size) };
    if tracked && error == 0 {
        // SAFETY: the caller's output, now the `size` bytes just allocated.
        let buffer = unsafe {
            let buffer = *out;
            ptr::write_bytes(buffer.cast::<u8>(), 0xa5, size);
            buffer
        };
        let slot = ALLOCATED.fetch_add(1, Ordering::SeqCst);
        assert!(slot < SLOTS, "more buffers than slots");
        FREED[slot].store(false, Ordering::SeqCst);
        ADDRESSES[slot].store(buffer as usize, Ordering::SeqCst);
    }
    error
}
/// libSystem's free, which first marks a recorded page-aligned buffer freed.
/// Its slot forgets the address, so a later allocation there is not taken
/// for it; freeing it again is libSystem's to refuse.
///
/// # Safety
/// free's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn free(pointer: *mut c_void) {
    static SYSTEM: AtomicUsize = AtomicUsize::new(0);
    if !pointer.is_null() {
        let allocated = ALLOCATED.load(Ordering::SeqCst).min(SLOTS);
        for (address, freed) in ADDRESSES[..allocated].iter().zip(&FREED) {
            if address
                .compare_exchange(pointer as usize, 0, Ordering::SeqCst, Ordering::SeqCst)
                .is_ok()
            {
                freed.store(true, Ordering::SeqCst);
            }
        }
    }
    // SAFETY: libSystem's free has this signature.
    let system: unsafe extern "C" fn(*mut c_void) =
        unsafe { mem::transmute(next_definition(c"free", &SYSTEM)) };
    // SAFETY: the caller's pointer, forwarded unchanged.
    unsafe { system(pointer) }
}
/// # Safety
/// ibv_get_device_list's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_get_device_list(count: *mut c_int) -> *mut *mut ibv_device {
    world(|w| {
        w.lists += 1;
        let group = w.groups.len();
        let mut armed = Group::default();
        if let Some((kind, failures, code)) = w.next_fail.take() {
            (armed.fail, armed.failures, armed.code) = (Some(kind), failures, code);
        }
        w.groups.push(armed);
        let mut list = Vec::new();
        for index in 0..w.devices.len() {
            // SAFETY: an integer, array and pointer record; zero is valid.
            let mut device = Box::new(unsafe { mem::zeroed::<ibv_device>() });
            let address = ptr::from_mut(device.as_mut());
            w.storage.push(Storage::Device(device));
            w.add(address as usize, None, group, index);
            list.push(address);
        }
        list.push(ptr::null_mut());
        let mut list = list.into_boxed_slice();
        let address = list.as_mut_ptr();
        w.storage.push(Storage::List(list));
        w.add(address as usize, Some(Kind::List), group, 0);
        // SAFETY: the caller's count output.
        unsafe { *count = w.devices.len() as c_int };
        address
    })
}
/// # Safety
/// ibv_free_device_list's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_free_device_list(list: *mut *mut ibv_device) {
    assert_eq!(world(|w| w.release(list.cast(), Kind::List)), 0);
}
/// # Safety
/// ibv_get_device_name's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_get_device_name(device: *mut ibv_device) -> *const c_char {
    world(|w| {
        let object = w.object(device.cast());
        assert!(object.kind.is_none() && object.live);
        w.devices[object.device].name.as_ptr()
    })
}
/// # Safety
/// ibv_open_device's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_open_device(device: *mut ibv_device) -> *mut ibv_context {
    world(|w| {
        let (group, index) = {
            let object = w.object(device.cast());
            (object.group, object.device)
        };
        // SAFETY: an integer and pointer record; zero is valid.
        let mut context = Box::new(unsafe { mem::zeroed::<ibv_context>() });
        let address = ptr::from_mut(context.as_mut());
        w.storage.push(Storage::Context(context));
        w.add(address as usize, Some(Kind::Context), group, index);
        address
    })
}
/// # Safety
/// ibv_close_device's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_close_device(context: *mut ibv_context) -> c_int {
    world(|w| w.release(context.cast(), Kind::Context))
}
/// The exported compatibility entry, which the SDK's macro reaches with a
/// zeroed record for a context that is not extended.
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
    world(|w| {
        w.live(context.cast(), Kind::Context);
        let index = w.object(context.cast()).device;
        // SAFETY: the caller's writable record.
        unsafe {
            (*attributes).state = if w.devices[index].active {
                ibv::IBV_PORT_ACTIVE
            } else {
                1 // IBV_PORT_DOWN
            };
            (*attributes).lid = 0x1200 + index as u16;
        }
    });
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
    world(|w| {
        w.live(context.cast(), Kind::Context);
        let device = w.object(context.cast()).device;
        // SAFETY: the caller's writable GID.
        unsafe { (*gid).raw = w.devices[device].gid };
    });
    0
}
/// # Safety
/// ibv_alloc_pd's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_alloc_pd(context: *mut ibv_context) -> *mut ibv_pd {
    world(|w| {
        let group = w.live(context.cast(), Kind::Context);
        // Creation allocates its buffers just before its PD.
        let allocated = ALLOCATED.load(Ordering::SeqCst);
        w.groups[group].buffers = (w.claimed..allocated).collect();
        w.claimed = allocated;
        if w.fails(3) {
            return ptr::null_mut();
        }
        w.token(Kind::Pd, group).cast()
    })
}
/// # Safety
/// ibv_dealloc_pd's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_dealloc_pd(pd: *mut ibv_pd) -> c_int {
    world(|w| w.release(pd.cast(), Kind::Pd))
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
    world(|w| {
        let group = w.live(pd.cast(), Kind::Pd);
        assert_eq!(
            (length, access),
            (w.slab_bytes, ibv::IBV_ACCESS_LOCAL_WRITE as c_int)
        );
        assert_eq!(slab as usize % page(), 0);
        // SAFETY: the creation's slab, `length` readable bytes.
        let bytes = unsafe { std::slice::from_raw_parts(slab.cast::<u8>(), length) };
        assert!(bytes.iter().all(|&b| b == 0), "a zeroed slab");
        w.groups[group].slab = slab as usize;
        if w.fails(4) {
            return ptr::null_mut();
        }
        w.token(Kind::Mr, group).cast()
    })
}
/// # Safety
/// ibv_dereg_mr's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_dereg_mr(mr: *mut ibv_mr) -> c_int {
    world(|w| w.release(mr.cast(), Kind::Mr))
}
/// # Safety
/// ibv_create_cq's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_create_cq(
    context: *mut ibv_context,
    entries: c_int,
    cq_context: *mut c_void,
    channel: *mut c_void,
    vector: c_int,
) -> *mut ibv_cq {
    world(|w| {
        let group = w.live(context.cast(), Kind::Context);
        assert_eq!(entries, w.entries as c_int);
        assert!(cq_context.is_null() && channel.is_null() && vector == 0);
        let first = w.groups[group].queues == 0;
        w.groups[group].queues += 1;
        if w.fails(if first { 5 } else { 6 }) {
            return ptr::null_mut();
        }
        let kind = if first { Kind::Send } else { Kind::Receive };
        w.token(kind, group).cast()
    })
}
/// # Safety
/// ibv_destroy_cq's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_destroy_cq(cq: *mut ibv_cq) -> c_int {
    world(|w| {
        let kind = w.object(cq.cast()).kind.unwrap();
        assert!(matches!(kind, Kind::Send | Kind::Receive));
        w.release(cq.cast(), kind)
    })
}
/// Grants one work request more than each send queue asked for and two
/// more for each receive queue.
///
/// # Safety
/// ibv_create_qp's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_create_qp(
    pd: *mut ibv_pd,
    attributes: *mut ibv_qp_init_attr,
) -> *mut ibv_qp {
    world(|w| {
        let group = w.live(pd.cast(), Kind::Pd);
        // SAFETY: the caller's initialized, writable attributes.
        let a = unsafe { &mut *attributes };
        assert_eq!(w.live(a.send_cq.cast(), Kind::Send), group);
        assert_eq!(w.live(a.recv_cq.cast(), Kind::Receive), group);
        assert!(a.qp_context.is_null() && a.srq.is_null());
        assert_eq!((a.qp_type, a.sq_sig_all), (ibv::IBV_QPT_UC, 0));
        let cap = &mut a.cap;
        let wr = w.work_requests;
        assert_eq!(
            (
                cap.max_send_wr,
                cap.max_recv_wr,
                cap.max_send_sge,
                cap.max_recv_sge,
                cap.max_inline_data
            ),
            (wr, wr, 1, 1, 0)
        );
        if w.fails(7) {
            return ptr::null_mut();
        }
        (cap.max_send_wr, cap.max_recv_wr) = (wr + 1, wr + 2);
        // SAFETY: an integer and pointer record; zero is valid.
        let mut qp = Box::new(unsafe { mem::zeroed::<ibv_qp>() });
        qp.qp_num = 0x5eed;
        let address = ptr::from_mut(qp.as_mut());
        w.storage.push(Storage::Qp(qp));
        w.add(address as usize, Some(Kind::Qp), group, 0);
        address
    })
}
/// # Safety
/// ibv_destroy_qp's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_destroy_qp(qp: *mut ibv_qp) -> c_int {
    world(|w| w.release(qp.cast(), Kind::Qp))
}
/// Reports a capacity three work requests beyond the request on each send
/// queue and four on each receive queue, not what creation granted, or one
/// short on the queue a case names.
///
/// # Safety
/// ibv_query_qp's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_query_qp(
    qp: *mut ibv_qp,
    _: *mut ibv_qp_attr,
    mask: c_int,
    initial: *mut ibv_qp_init_attr,
) -> c_int {
    assert_eq!(mask, ibv::IBV_QP_CAP as c_int);
    world(|w| {
        w.live(qp.cast(), Kind::Qp);
        w.queries += 1;
        let wr = w.work_requests;
        // SAFETY: the caller's writable record.
        let cap = unsafe { &mut (*initial).cap };
        cap.max_send_wr = if w.short_send { wr - 1 } else { wr + 3 };
        cap.max_recv_wr = if w.short_receive { wr - 1 } else { wr + 4 };
        if w.fail_step == 8 { w.fail_errno } else { 0 }
    })
}
/// # Safety
/// ibv_modify_qp's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_modify_qp(
    qp: *mut ibv_qp,
    attributes: *mut ibv_qp_attr,
    mask: c_int,
) -> c_int {
    // SAFETY: the caller's initialized attributes.
    let a = unsafe { &*attributes };
    assert_eq!(
        (a.qp_state, a.pkey_index, a.port_num, a.qp_access_flags),
        (ibv::IBV_QPS_INIT, 0, 1, 0)
    );
    assert_eq!(
        mask,
        (ibv::IBV_QP_STATE | ibv::IBV_QP_PKEY_INDEX | ibv::IBV_QP_PORT | ibv::IBV_QP_ACCESS_FLAGS)
            as c_int
    );
    world(|w| {
        w.live(qp.cast(), Kind::Qp);
        w.inits += 1;
        if w.fail_step == 9 { w.fail_errno } else { 0 }
    })
}

/// A server lane's geometry: a 4 MiB slab, a 64 KiB staging buffer, 771
/// work requests on each queue, read back.
fn server() -> Config {
    geometry(4 << 20, 64 << 10, true)
}
/// A reader's: no staging buffer, and the capacity create_qp grants stands.
fn reader() -> Config {
    geometry(4 << 20, 0, false)
}
fn geometry(slab_bytes: usize, staging_bytes: usize, verify_capacity: bool) -> Config {
    Config {
        name: c"rdma_en7".as_ptr(),
        gid: GID.as_ptr(),
        slab_bytes,
        data_bytes: slab_bytes - 2 * protocol::TLShareControlFrameBytes as usize,
        staging_bytes,
        work_requests: 771,
        entries: 11,
        verify_capacity,
    }
}
fn create(config: &Config) -> Setup {
    world(|w| {
        (w.slab_bytes, w.work_requests, w.entries) =
            (config.slab_bytes, config.work_requests, config.entries);
    });
    // SAFETY: a complete record whose name and GID are static.
    unsafe { RotorFSCreateEndpoint(config) }
}
fn destroy(owner: *mut c_void) -> Retirement {
    // SAFETY: the unique owner a creation returned, with no borrower.
    unsafe { RotorFSDestroyRDMAOwner(owner) }
}
fn reap() -> Retirement {
    // SAFETY: an exported call with no input.
    unsafe { RotorFSReapRDMAResources() }
}
fn group_of(handle: *mut c_void) -> usize {
    world(|w| w.object(handle).group)
}
fn trace(group: usize) -> String {
    world(|w| w.groups[group].trace.clone())
}
/// Nothing is retained, every handle a device list led to is released, and
/// every buffer is freed.
fn released() {
    let pending = reap();
    assert_eq!((pending.remaining, pending.error), (0, 0));
    world(|w| {
        for object in w.objects.values() {
            assert!(
                object.kind.is_none() || !object.live,
                "{:?} live",
                object.kind
            );
        }
    });
    buffers_freed();
}

/// Server and reader geometry: each verbs call's arguments, the capacity each
/// reports, and release in dependency order with the buffers freed last.
fn creation_and_release_in_order() {
    reset();
    let result = create(&server());
    assert_eq!(
        (result.error, result.stage, result.created_error),
        (0, 0, 0)
    );
    assert!(!result.owner.is_null());
    let view = result.view;
    let group = group_of(view.context);
    world(|w| {
        let kinds = [
            (view.qp, Kind::Qp),
            (view.mr, Kind::Mr),
            (view.send, Kind::Send),
            (view.receive, Kind::Receive),
            (view.pd, Kind::Pd),
            (view.context, Kind::Context),
            (view.devices, Kind::List),
        ];
        for (handle, kind) in kinds {
            assert_eq!(w.live(handle, kind), group);
        }
        assert_eq!(w.groups[group].slab, view.slab as usize);
        let buffers: Vec<usize> = w.groups[group]
            .buffers
            .iter()
            .map(|&slot| ADDRESSES[slot].load(Ordering::SeqCst))
            .collect();
        assert_eq!(buffers, [view.slab as usize, view.staging as usize]);
        assert_eq!((w.queries, w.inits), (1, 1));
    });
    assert_eq!(view.staging as usize % page(), 0);
    // SAFETY: the owner's 64 KiB staging buffer, live until it is destroyed.
    let staging = unsafe { std::slice::from_raw_parts(view.staging.cast::<u8>(), 64 << 10) };
    assert!(staging.iter().all(|&b| b == 0));
    // The capacity the queue pair reports when asked, not what creation granted.
    assert_eq!((result.send_wr, result.receive_wr), (774, 775));
    assert_eq!(
        (view.slab_bytes, view.data_bytes, view.staging_bytes),
        (
            4 << 20,
            (4 << 20) - 2 * protocol::TLShareControlFrameBytes as usize,
            64 << 10
        )
    );
    // The local peer record: this port's LID, GID index 1, the queue pair's
    // number, an initial packet sequence number below 2^24, and the GID.
    let word = |at: usize| u32::from_be_bytes(result.peer[at..at + 4].try_into().unwrap());
    assert_eq!(
        (word(0) as u64, word(4) as u64),
        (
            protocol::TLRangePeerMagic as u64,
            protocol::TLRangeProtocolVersion as u64
        )
    );
    assert_eq!(&result.peer[8..12], &[0x12, 0x00, 0, 1]);
    assert_eq!(word(12), 0x5eed);
    assert!(word(16) < 0x00ff_ffff);
    assert_eq!(&result.peer[20..36], &GID);
    // SAFETY: the name of the owner's live device list.
    let name = unsafe { std::ffi::CStr::from_ptr(result.name) };
    assert_eq!(name, c"rdma_en7");
    assert_eq!(trace(group), "");
    let retired = destroy(result.owner);
    assert_eq!((retired.remaining, retired.error), (0, 0));
    assert_eq!(trace(group), RELEASE_ORDER);
    // The destroying call itself freed both buffers.
    buffers_freed();
    released();

    reset();
    let result = create(&reader());
    assert!(!result.owner.is_null() && result.view.staging.is_null());
    // The capacity creation granted.
    assert_eq!((result.send_wr, result.receive_wr), (772, 773));
    world(|w| assert_eq!((w.queries, w.inits), (0, 1)));
    let group = group_of(result.view.context);
    world(|w| assert_eq!(w.groups[group].buffers.len(), 1));
    assert_eq!(destroy(result.owner).remaining, 0);
    assert_eq!(trace(group), RELEASE_ORDER);
    released();
    assert_eq!(destroy(ptr::null_mut()).remaining, 0);
}
/// Each step's failure reports its own errno and stage, and the group
/// releases what it acquired, in order, with nothing retained.
fn creation_failures_by_stage() {
    let cases: [(c_uint, c_int, &str); 9] = [
        (1, libc::ENOMEM, "CL"),
        (2, libc::ENOMEM, "CL"),
        (3, libc::EACCES, "CL"),
        (4, libc::ENOMEM, "PCL"),
        (5, libc::ENOSPC, "MPCL"),
        (6, libc::ENOSPC, "MSPCL"),
        (7, libc::EAGAIN, "MSRPCL"),
        (8, libc::EINVAL, RELEASE_ORDER),
        (9, libc::EIO, RELEASE_ORDER),
    ];
    for (stage, error, released_trace) in cases {
        reset();
        if stage <= 2 {
            FAIL_BUFFER.store(stage, Ordering::SeqCst);
            BUFFER_ERROR.store(error, Ordering::SeqCst);
        } else {
            world(|w| (w.fail_step, w.fail_errno) = (stage, error));
        }
        let result = create(&server());
        assert!(result.owner.is_null() && result.view.qp.is_null() && result.view.slab.is_null());
        assert_eq!((result.error, result.stage), (error, 5));
        assert_eq!(
            (result.created_error, result.created_stage, result.retained),
            (error, stage, 0)
        );
        assert_eq!(trace(0), released_trace);
        world(|w| assert_eq!(w.inits, u32::from(stage == 9)));
        released();
    }
    // A queue pair granted fewer work requests than asked for on either
    // queue never reaches INIT.
    for (short_send, short_receive) in [(true, false), (false, true)] {
        reset();
        world(|w| (w.short_send, w.short_receive) = (short_send, short_receive));
        let result = create(&server());
        assert_eq!(
            (result.error, result.created_stage, result.retained),
            (libc::EIO, 8, 0)
        );
        world(|w| assert_eq!((w.queries, w.inits), (1, 0)));
        released();
    }
    // A step that leaves no errno reports EIO; a buffer without one, ENOMEM.
    reset();
    world(|w| (w.fail_step, w.fail_errno) = (3, 0));
    let result = create(&server());
    assert_eq!((result.created_error, result.created_stage), (libc::EIO, 3));
    released();
    reset();
    FAIL_BUFFER.store(1, Ordering::SeqCst);
    BUFFER_ERROR.store(-1, Ordering::SeqCst);
    let result = create(&server());
    assert_eq!(
        (result.created_error, result.created_stage),
        (libc::ENOMEM, 1)
    );
    released();
}
/// A destructor that fails keeps its handle, everything after it and the
/// buffers; creation is refused until a reap releases the rest in order.
fn failed_destructors_keep_the_group() {
    for (index, kind) in DESTROYED.into_iter().enumerate() {
        reset();
        let result = create(&server());
        let group = group_of(result.view.context);
        world(|w| {
            let g = &mut w.groups[group];
            (g.fail, g.failures, g.code) = (Some(kind), 3, libc::EBUSY);
        });
        let stage = index as c_uint + 1;
        let retired = destroy(result.owner);
        assert_eq!(
            (retired.remaining, retired.error, retired.stage),
            (1, libc::EBUSY, stage)
        );
        assert_eq!(trace(group), RELEASE_ORDER[..index]);
        // The retained group still owns both buffers.
        world(|w| assert!(w.holds_buffers(group) && w.groups[group].buffers.len() == 2));
        // The refused creation's own reap fails a second time.
        let lists = world(|w| w.lists);
        let refused = create(&server());
        assert!(refused.owner.is_null());
        assert_eq!((refused.error, refused.stage), (libc::EBUSY, 1));
        assert_eq!(world(|w| w.lists), lists);
        let pending = reap();
        assert_eq!(
            (pending.remaining, pending.error, pending.stage),
            (1, libc::EBUSY, stage)
        );
        assert_eq!(trace(group), RELEASE_ORDER[..index]);
        let pending = reap();
        assert_eq!((pending.remaining, pending.error, pending.stage), (0, 0, 0));
        assert_eq!(trace(group), RELEASE_ORDER);
        world(|w| {
            for released in DESTROYED {
                let calls = w.groups[group].destroys[released as usize];
                assert_eq!(calls, if released == kind { 4 } else { 1 });
            }
        });
        released();
    }
    // A destructor's negative result is EIO.
    reset();
    let result = create(&server());
    let group = group_of(result.view.context);
    world(|w| {
        let g = &mut w.groups[group];
        (g.fail, g.failures, g.code) = (Some(Kind::Qp), 1, -1);
    });
    let retired = destroy(result.owner);
    assert_eq!(
        (retired.remaining, retired.error, retired.stage),
        (1, libc::EIO, 1)
    );
    released();
}
/// A creation whose teardown fails keeps its own errno and stage, retains
/// the group with its buffers, and holds every later creation at EBUSY.
fn failed_rollback_keeps_the_creation_error() {
    reset();
    world(|w| {
        (w.fail_step, w.fail_errno) = (9, libc::EIO);
        w.next_fail = Some((Kind::Qp, u32::MAX, libc::EBUSY));
    });
    let result = create(&server());
    assert_eq!(
        (
            result.error,
            result.created_error,
            result.created_stage,
            result.retained
        ),
        (libc::EIO, libc::EIO, 9, 1)
    );
    world(|w| {
        // The retained group still owns both buffers.
        assert!(w.holds_buffers(0) && w.groups[0].buffers.len() == 2);
        w.fail_step = 0;
    });
    let refused = create(&reader());
    assert_eq!((refused.error, refused.stage), (libc::EBUSY, 1));
    world(|w| assert_eq!((w.lists, PAGE_BUFFERS.load(Ordering::SeqCst)), (1, 2)));
    assert_eq!(reap().remaining, 1);
    world(|w| w.groups[0].failures = 0);
    released();
    assert_eq!(trace(0), RELEASE_ORDER);
}
/// An impossible configuration is refused before the device list is read.
fn validation_before_allocation() {
    reset();
    let faults: [fn(&mut Config); 10] = [
        |c| c.slab_bytes = 0,
        |c| c.data_bytes = c.slab_bytes + 1,
        |c| c.slab_bytes = isize::MAX as usize + 1,
        |c| c.staging_bytes = isize::MAX as usize + 1,
        |c| c.work_requests = 0,
        |c| c.entries = 0,
        |c| c.entries = c_int::MAX as u32 + 1,
        |c| (c.name, c.gid) = (ptr::null(), ptr::null()),
        |c| c.gid = ZERO_GID.as_ptr(),
        |c| c.gid = MULTICAST_GID.as_ptr(),
    ];
    for fault in faults {
        let mut config = server();
        fault(&mut config);
        let result = create(&config);
        assert!(result.owner.is_null());
        assert_eq!((result.error, result.stage), (libc::EINVAL, 4));
    }
    // SAFETY: a null record is refused before anything is read.
    let result = unsafe { RotorFSCreateEndpoint(ptr::null()) };
    assert_eq!((result.error, result.stage), (libc::EINVAL, 4));
    world(|w| assert_eq!(w.lists, 0));
    assert_eq!(PAGE_BUFFERS.load(Ordering::SeqCst), 0);
    released();
}
/// Eight threads each retire a group whose destructor at some stage fails
/// once, then reap until their own group is released, a hundred times over.
/// Creation stays on this thread: it is refused while any group is retained.
fn eight_threads_retire_and_reap() {
    const THREADS: usize = 8;
    const ROUNDS: usize = 100;
    reset();
    let owners = Mutex::new([0usize; THREADS]);
    let groups = Mutex::new([0usize; THREADS]);
    let start = Barrier::new(THREADS + 1);
    let end = Barrier::new(THREADS + 1);
    thread::scope(|scope| {
        for lane in 0..THREADS {
            let (owners, groups, start, end) = (&owners, &groups, &start, &end);
            scope.spawn(move || {
                for _ in 0..ROUNDS {
                    start.wait();
                    let owner = owners.lock().unwrap()[lane] as *mut c_void;
                    let group = groups.lock().unwrap()[lane];
                    destroy(owner);
                    while world(|w| w.groups[group].trace.len()) < RELEASE_ORDER.len() {
                        reap();
                        thread::yield_now();
                    }
                    end.wait();
                }
            });
        }
        for round in 0..ROUNDS {
            // Each round's sixteen buffers take the slots afresh.
            clear_buffers();
            world(|w| w.claimed = 0);
            for lane in 0..THREADS {
                let result = create(&geometry(64 << 10, 4 << 10, true));
                assert!(!result.owner.is_null());
                let group = group_of(result.view.context);
                let kind = DESTROYED[(round * THREADS + lane) % DESTROYED.len()];
                world(|w| {
                    let g = &mut w.groups[group];
                    (g.fail, g.failures, g.code) = (Some(kind), 1, libc::EBUSY);
                });
                owners.lock().unwrap()[lane] = result.owner as usize;
                groups.lock().unwrap()[lane] = group;
            }
            start.wait();
            end.wait();
            assert_eq!(reap().remaining, 0);
            buffers_freed();
            for group in *groups.lock().unwrap() {
                world(|w| {
                    let g = &w.groups[group];
                    assert_eq!(g.trace, RELEASE_ORDER);
                    assert_eq!(g.buffers.len(), 2);
                    let kind = g.fail.unwrap();
                    for released in DESTROYED {
                        let calls = g.destroys[released as usize];
                        assert_eq!(calls, if released == kind { 2 } else { 1 });
                    }
                });
            }
        }
    });
    released();
}

fn main() {
    let cases: [(&str, fn()); 6] = [
        (
            "creation_and_release_in_order",
            creation_and_release_in_order,
        ),
        ("creation_failures_by_stage", creation_failures_by_stage),
        (
            "failed_destructors_keep_the_group",
            failed_destructors_keep_the_group,
        ),
        (
            "failed_rollback_keeps_the_creation_error",
            failed_rollback_keeps_the_creation_error,
        ),
        ("validation_before_allocation", validation_before_allocation),
        (
            "eight_threads_retire_and_reap",
            eight_threads_retire_and_reap,
        ),
    ];
    for (name, case) in cases {
        case();
        println!("verbs resources {name} ... ok");
    }
    println!("verbs resources: {} cases passed", cases.len());
}
