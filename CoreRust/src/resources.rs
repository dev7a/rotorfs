//! The librdma resources one queue pair uses, created and exclusively owned
//! here: the device list and the context selected from it, a protection
//! domain, the zeroed slab and the memory region that registers it, an
//! optional staging buffer, a send and a receive completion queue, and the
//! queue pair, moved to INIT. Native code and the transfer loops borrow these
//! handles, through the owner's view, until retirement; no borrower may
//! survive that boundary.
//! Retirement destroys the queue pair first, since only its destruction proves
//! the device issues no more DMA into the slab, then each dependency in turn,
//! and frees the buffers last. A destructor that fails keeps its resource and
//! everything after it in the process-wide retirement list, which a later reap
//! retries and which refuses new creation with EBUSY while it holds anything.
use crate::{ibv, protocol};
use errno::{errno, set_errno};
use std::{
    ffi::{CStr, c_char, c_int, c_uint, c_void},
    io::{self, Write},
    mem::{self, MaybeUninit},
    ptr,
    sync::Mutex,
};

/// The port every queue pair uses, and the index of the GID it routes from.
pub(crate) const PORT: u8 = 1;
pub(crate) const GID_INDEX: c_int = 1;

/// One group's handles and buffers: owned by an `Owner`, borrowed through its
/// view. Any may be null after a partial setup.
#[derive(Clone, Copy, Default)]
#[repr(C)]
pub struct Resources {
    pub(crate) qp: *mut ibv::ibv_qp,
    pub(crate) mr: *mut ibv::ibv_mr,
    pub(crate) send: *mut ibv::ibv_cq,
    pub(crate) receive: *mut ibv::ibv_cq,
    pub(crate) pd: *mut ibv::ibv_pd,
    pub(crate) context: *mut ibv::ibv_context,
    pub(crate) devices: *mut *mut ibv::ibv_device,
    pub(crate) slab: *mut c_void,
    pub(crate) staging: *mut c_void,
    /// The slab's length, the leading part of it its data slots take (any
    /// control frames follow them), and the staging buffer's length.
    pub(crate) slab_bytes: usize,
    pub(crate) data_bytes: usize,
    pub(crate) staging_bytes: usize,
}
#[derive(Default)]
#[repr(C)]
pub struct Retirement {
    pub(crate) remaining: usize,
    pub(crate) error: c_int,
    pub(crate) stage: c_uint,
}
/// The unique owner of one group of resources.
pub struct Owner {
    resources: Resources,
}
// SAFETY: an owner holds its handles exclusively. Native borrowers stop before
// retirement takes it, and RETIRED serializes every release.
unsafe impl Send for Owner {}
static RETIRED: Mutex<Vec<Owner>> = Mutex::new(Vec::new());

impl Owner {
    /// # Safety
    /// Each non-null member is a live handle librdma created, or for a buffer
    /// a posix_memalign allocation, that nothing else owns, and every borrower
    /// of it has stopped.
    pub(crate) unsafe fn new(resources: Resources) -> Self {
        Self { resources }
    }
    /// Borrowed aliases for native I/O. They carry no release authority.
    pub(crate) fn view(&self) -> Resources {
        self.resources
    }
    fn release(&mut self) -> Result<(), (c_int, c_uint)> {
        let r = &mut self.resources;
        // The queue pair's destruction establishes that this group can no
        // longer issue DMA. Each dependency stays live while a destructor
        // before it fails.
        destroy(&mut r.qp, ibv::ibv_destroy_qp, 1)?;
        destroy(&mut r.mr, ibv::ibv_dereg_mr, 2)?;
        destroy(&mut r.send, ibv::ibv_destroy_cq, 3)?;
        destroy(&mut r.receive, ibv::ibv_destroy_cq, 4)?;
        destroy(&mut r.pd, ibv::ibv_dealloc_pd, 5)?;
        destroy(&mut r.context, ibv::ibv_close_device, 6)?;
        if !r.devices.is_null() {
            // SAFETY: the context opened from this list is closed; librdma
            // permits freeing a list after opening a device from it.
            unsafe { ibv::ibv_free_device_list(r.devices) };
            r.devices = ptr::null_mut();
        }
        for buffer in [&mut r.slab, &mut r.staging] {
            if !buffer.is_null() {
                // SAFETY: the queue pair is destroyed and the memory region
                // deregistered, so no device or CPU borrower remains; each is
                // a distinct posix_memalign allocation.
                unsafe { libc::free(*buffer) };
                *buffer = ptr::null_mut();
            }
        }
        Ok(())
    }
}
/// Destroys one live handle. A failure, EIO when the destructor returns a
/// negative value, leaves the handle owned and names its stage.
fn destroy<T>(
    handle: &mut *mut T,
    destructor: unsafe extern "C" fn(*mut T) -> c_int,
    stage: c_uint,
) -> Result<(), (c_int, c_uint)> {
    if handle.is_null() {
        return Ok(());
    }
    // SAFETY: the owner's live handle of the type this destructor takes;
    // everything that depends on it is already released.
    let error = unsafe { destructor(*handle) };
    if error != 0 {
        return Err((if error > 0 { error } else { libc::EIO }, stage));
    }
    *handle = ptr::null_mut();
    Ok(())
}
pub(crate) fn retire(mut owner: Owner) -> Retirement {
    let mut retired = RETIRED.lock().expect("RDMA retirement lock poisoned");
    let mut result = Retirement::default();
    if let Err((error, stage)) = owner.release() {
        result.error = error;
        result.stage = stage;
        retired.push(owner);
    }
    result.remaining = retired.len();
    result
}
/// Retries every retired group. While any remains, creation fails with EBUSY.
/// The core calls it in Rust; the verbs and reader session tests call it
/// through their own declarations.
#[unsafe(no_mangle)]
pub extern "C" fn RotorFSReapRDMAResources() -> Retirement {
    let mut retired = RETIRED.lock().expect("RDMA retirement lock poisoned");
    let mut result = Retirement::default();
    retired.retain_mut(|owner| match owner.release() {
        Ok(()) => false,
        Err((error, stage)) => {
            if result.error == 0 {
                result.error = error;
                result.stage = stage;
            }
            true
        }
    });
    result.remaining = retired.len();
    result
}
/// # Safety
/// Owner is null or the unique live pointer returned by creation. All native
/// aliases and CPU borrowers are gone; device operations may still be in flight.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSDestroyRDMAOwner(owner: *mut Owner) -> Retirement {
    if owner.is_null() {
        return Retirement::default();
    }
    // SAFETY: consume exactly once. A failed release moves the owned resource
    // group into retirement, independently of this now-freed allocation.
    retire(unsafe { *Box::from_raw(owner) })
}
/// The handles and buffers native transfer loops borrow, at an address that
/// stays put until the owner is destroyed; null for a null owner.
///
/// # Safety
/// Owner is null or a live pointer returned by creation.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSRDMAOwnerView(owner: *const Owner) -> *const Resources {
    // SAFETY: the caller's live owner, boxed since creation, or null.
    unsafe { owner.as_ref() }.map_or(ptr::null(), |owner| &owner.resources)
}

fn errno_or(missing: c_int) -> c_int {
    let error = errno().0;
    if error > 0 { error } else { missing }
}

/// A device context opened during discovery, retired when dropped unless a
/// group keeps it.
pub(crate) struct Context(*mut ibv::ibv_context);
impl Context {
    /// # Safety
    /// `device` is a live device of a list that outlives this context's use.
    pub(crate) unsafe fn open(device: *mut ibv::ibv_device) -> Option<Self> {
        // SAFETY: the caller's live device.
        let context = unsafe { ibv::ibv_open_device(device) };
        (!context.is_null()).then_some(Self(context))
    }
    /// Port 1's attributes, or the query's errno (EIO when it set none).
    pub(crate) fn port(&self) -> Result<ibv::ibv_port_attr, c_int> {
        let mut attributes = MaybeUninit::<ibv::ibv_port_attr>::zeroed();
        // SAFETY: a live context and an exclusive record.
        if unsafe { ibv::query_port(self.0, PORT, attributes.as_mut_ptr()) } != 0 {
            return Err(errno_or(libc::EIO));
        }
        // SAFETY: an all-integer record, zeroed and then filled by the query.
        Ok(unsafe { attributes.assume_init() })
    }
    /// The GID at index 1 of port 1.
    pub(crate) fn gid(&self) -> Option<[u8; 16]> {
        let mut gid = ibv::ibv_gid { raw: [0; 16] };
        // SAFETY: a live context and an exclusive record.
        (unsafe { ibv::ibv_query_gid(self.0, PORT, GID_INDEX, &mut gid) } == 0).then_some(gid.raw)
    }
    fn keep(mut self) -> *mut ibv::ibv_context {
        mem::replace(&mut self.0, ptr::null_mut())
    }
}
/// A context that fails to close stays retained and names its stage and
/// error on stderr; errno survives either way.
impl Drop for Context {
    fn drop(&mut self) {
        if self.0.is_null() {
            return;
        }
        let saved = errno();
        // SAFETY: an exclusively owned context with no dependent resource or
        // borrower; the owner keeps it if its close fails.
        let retired = retire(unsafe {
            Owner::new(Resources {
                context: self.0,
                ..Resources::default()
            })
        });
        if retired.error != 0 {
            let _ = writeln!(
                io::stderr(),
                "RDMA teardown retained resources at stage {} (error {})",
                retired.stage,
                retired.error
            );
        }
        set_errno(saved);
    }
}

/// What creation needs: the device, and the geometry of its queue pair.
pub(crate) struct Config<'a> {
    /// The device's name. With a GID, the one active port that carries it
    /// must be this device's; without one, this is the one device by the name
    /// whose port is active with a valid GID.
    pub(crate) name: Option<&'a CStr>,
    /// The GID at index 1 of port 1 the device must carry.
    pub(crate) gid: Option<&'a [u8; 16]>,
    pub(crate) slab_bytes: usize,
    /// The slab's leading bytes the data slots take; control frames, if
    /// any, follow them.
    pub(crate) data_bytes: usize,
    /// Zero for no staging buffer.
    pub(crate) staging_bytes: usize,
    /// The work requests each queue of the queue pair holds.
    pub(crate) work_requests: u32,
    /// The entries each completion queue holds.
    pub(crate) entries: u32,
    /// Read the queue pair's capacity back and require `work_requests`.
    pub(crate) verify_capacity: bool,
}
impl Config<'_> {
    fn valid(&self) -> bool {
        (self.name.is_some() || self.gid.is_some())
            && self.gid.is_none_or(|gid| protocol::gid_valid(gid))
            && self.slab_bytes != 0
            && self.slab_bytes <= isize::MAX as usize
            && self.data_bytes <= self.slab_bytes
            && self.staging_bytes <= isize::MAX as usize
            && self.work_requests != 0
            && self.entries != 0
            && self.entries <= c_int::MAX as u32
    }
}
/// A creation's result as native code reads it: the owner and its borrowed
/// aliases with the capacity the queue pair reports, or the failed step.
#[derive(Default)]
#[repr(C)]
pub struct Created {
    pub(crate) owner: *mut Owner,
    pub(crate) view: Resources,
    pub(crate) error: c_int,
    pub(crate) stage: c_uint,
    pub(crate) retained: usize,
    pub(crate) send_wr: u32,
    pub(crate) receive_wr: u32,
}

core_layout! {
    RotorFSRDMAResources(Resources): size 96, align 8 {
        queuePair = qp: 0,
        memoryRegion = mr: 8,
        sendQueue = send: 16,
        receiveQueue = receive: 24,
        protectionDomain = pd: 32,
        context: 40,
        deviceList = devices: 48,
        slab: 56,
        staging: 64,
        slabBytes = slab_bytes: 72,
        dataBytes = data_bytes: 80,
        stagingBytes = staging_bytes: 88,
    }
    RotorFSRDMARetirement(Retirement): size 16, align 8 {
        remaining: 0,
        error: 8,
        stage: 12,
    }
    RotorFSRDMACreated(Created): size 128, align 8 {
        owner: 0,
        view: 8,
        error: 104,
        stage: 108,
        retained: 112,
        sendWR = send_wr: 120,
        receiveWR = receive_wr: 124,
    }
}

/// A created group and the facts its local peer record carries.
pub(crate) struct Acquired {
    /// The owner, a unique pointer the caller consumes exactly once.
    pub(crate) created: Created,
    /// The device's name, which lives as long as the owner's device list.
    pub(crate) name: *const c_char,
    pub(crate) lid: u16,
    pub(crate) gid: [u8; 16],
}
/// Why creation failed. Nothing acquired stays with the caller.
pub(crate) enum Failure {
    /// An earlier group awaits its reap.
    Busy,
    /// The configuration names no device, or its geometry is impossible.
    Invalid,
    /// librdma's device list could not be read; the errno it left.
    List(c_int),
    /// No device, or more than one, has the requested active port.
    Selection,
    /// A step after selection failed, with its errno and stage and the
    /// groups now awaiting a reap.
    Allocation {
        error: c_int,
        stage: c_uint,
        retained: usize,
    },
}
impl Failure {
    /// The errno: librdma's for the device list, the step's for allocation.
    pub(crate) fn error(&self) -> c_int {
        match self {
            Self::Busy => libc::EBUSY,
            Self::Invalid => libc::EINVAL,
            Self::List(error) => *error,
            Self::Selection => libc::ENODEV,
            Self::Allocation { error, .. } => *error,
        }
    }
    /// 1 prior retirement, 2 device list, 3 selection, 4 configuration,
    /// 5 allocation.
    pub(crate) fn stage(&self) -> c_uint {
        match self {
            Self::Busy => 1,
            Self::List(_) => 2,
            Self::Selection => 3,
            Self::Invalid => 4,
            Self::Allocation { .. } => 5,
        }
    }
    /// The failed step's record, or an empty one before allocation.
    pub(crate) fn created(self) -> Created {
        match self {
            Self::Allocation {
                error,
                stage,
                retained,
            } => Created {
                error,
                stage,
                retained,
                ..Created::default()
            },
            _ => Created::default(),
        }
    }
}

/// A group under construction. An early return retires what it acquired.
struct Acquiring(Resources);
impl Acquiring {
    fn take(&mut self) -> Resources {
        mem::take(&mut self.0)
    }
}
impl Drop for Acquiring {
    fn drop(&mut self) {
        // SAFETY: the group's handles, acquired here and never published.
        retire(unsafe { Owner::new(self.take()) });
    }
}

/// Selects the device and creates the group. A context opened but not
/// selected is retired at once; a group that fails part way is retired whole,
/// and its creation error survives a failed teardown.
pub(crate) fn create(config: &Config) -> Result<Acquired, Failure> {
    if RotorFSReapRDMAResources().remaining != 0 {
        return Err(Failure::Busy);
    }
    if !config.valid() {
        return Err(Failure::Invalid);
    }
    let mut group = Acquiring(Resources::default());
    let mut count = 0;
    // SAFETY: an exclusive count output; a list returned belongs to the group.
    group.0.devices = unsafe { ibv::ibv_get_device_list(&mut count) };
    if group.0.devices.is_null() {
        return Err(Failure::List(errno_or(libc::EIO)));
    }
    if count < 0 {
        return Err(Failure::List(libc::EIO));
    }
    // SAFETY: the group's list holds `count` live devices.
    let (name, lid, gid) = unsafe { select(&mut group.0, count as usize, config) }?;
    let (send_wr, receive_wr) = match allocate(&mut group.0, config) {
        Ok(capacity) => capacity,
        Err((error, stage)) => {
            // SAFETY: the partial group, acquired here and never published.
            let retained = retire(unsafe { Owner::new(group.take()) }).remaining;
            return Err(Failure::Allocation {
                error,
                stage,
                retained,
            });
        }
    };
    // SAFETY: the complete group, acquired here; its aliases are published below.
    let owner = Box::new(unsafe { Owner::new(group.take()) });
    let view = owner.view();
    Ok(Acquired {
        created: Created {
            owner: Box::into_raw(owner),
            view,
            send_wr,
            receive_wr,
            ..Created::default()
        },
        name,
        lid,
        gid,
    })
}

/// Opens each candidate device and keeps the context of the one whose port 1
/// is active and carries the GID, or, given a name alone, a valid GID. A GID
/// that two ports carry selects neither, whatever their names.
///
/// # Safety
/// `group.devices` holds `count` live devices.
unsafe fn select(
    group: &mut Resources,
    count: usize,
    config: &Config,
) -> Result<(*const c_char, u16, [u8; 16]), Failure> {
    let mut matches = 0usize;
    let mut selected = None;
    for index in 0..count {
        // SAFETY: the caller's list holds `count` live devices.
        let device = unsafe { *group.devices.add(index) };
        // SAFETY: a live device; its name lives as long as the list.
        let name = unsafe { ibv::ibv_get_device_name(device) };
        let named = !name.is_null()
            && config.name.is_none_or(|wanted| {
                // SAFETY: librdma's names are NUL-terminated.
                (unsafe { CStr::from_ptr(name) }) == wanted
            });
        // A name alone picks the candidates before any is opened.
        if config.gid.is_none() && !named {
            continue;
        }
        // SAFETY: a live device of the group's list.
        let Some(candidate) = (unsafe { Context::open(device) }) else {
            continue;
        };
        let Ok(port) = candidate.port() else {
            continue;
        };
        if port.state != ibv::IBV_PORT_ACTIVE {
            continue;
        }
        let Some(gid) = candidate.gid() else {
            continue;
        };
        let carried = match config.gid {
            Some(wanted) => gid.iter().zip(wanted).fold(0u8, |d, (a, b)| d | (a ^ b)) == 0,
            None => protocol::gid_valid(&gid),
        };
        if !carried {
            continue;
        }
        matches += 1;
        if group.context.is_null() && named {
            group.context = candidate.keep();
            selected = Some((name, port.lid, gid));
        }
    }
    selected.filter(|_| matches == 1).ok_or(Failure::Selection)
}

/// Acquires the buffers, protection domain, memory region, completion queues
/// and queue pair in dependency order, reads the queue pair's capacity back
/// when asked, and moves it to INIT. Returns the capacity each queue reports,
/// or the errno and stage of the failed step: 0 a group awaiting its reap,
/// 1 slab, 2 staging, 3 PD, 4 MR, 5 send CQ, 6 receive CQ, 7 QP, 8 capacity,
/// 9 INIT. A missing or negative errno is ENOMEM for a buffer and EIO for
/// a verbs step.
fn allocate(r: &mut Resources, config: &Config) -> Result<(u32, u32), (c_int, c_uint)> {
    // A candidate retired during selection may have failed to close.
    if RotorFSReapRDMAResources().remaining != 0 {
        return Err((libc::EBUSY, 0));
    }
    // SAFETY: a query with no input.
    let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) } as usize;
    for (buffer, recorded, length, stage) in [
        (&mut r.slab, &mut r.slab_bytes, config.slab_bytes, 1),
        (
            &mut r.staging,
            &mut r.staging_bytes,
            config.staging_bytes,
            2,
        ),
    ] {
        if length == 0 {
            continue;
        }
        let mut allocated = ptr::null_mut();
        // SAFETY: an exclusive output, the page size (a power of two and a
        // multiple of the pointer size) and a validated nonzero length.
        let error = unsafe { libc::posix_memalign(&mut allocated, page, length) };
        if error != 0 {
            return Err((if error > 0 { error } else { libc::ENOMEM }, stage));
        }
        // SAFETY: `length` writable bytes the group now owns.
        unsafe { ptr::write_bytes(allocated.cast::<u8>(), 0, length) };
        *buffer = allocated;
        *recorded = length;
    }
    r.data_bytes = config.data_bytes;
    // SAFETY: the selected context, live and owned by the group.
    r.pd = unsafe { ibv::ibv_alloc_pd(r.context) };
    if r.pd.is_null() {
        return Err((errno_or(libc::EIO), 3));
    }
    // SAFETY: the group's live PD and slab. The owner deregisters the region
    // before it frees the slab.
    r.mr = unsafe {
        ibv::ibv_reg_mr(
            r.pd,
            r.slab,
            config.slab_bytes,
            ibv::IBV_ACCESS_LOCAL_WRITE as c_int,
        )
    };
    if r.mr.is_null() {
        return Err((errno_or(libc::EIO), 4));
    }
    let context = r.context;
    for (queue, stage) in [(&mut r.send, 5), (&mut r.receive, 6)] {
        // SAFETY: the live context, with no completion channel or context
        // attached; validation bounded the entries to the native int.
        *queue = unsafe {
            ibv::ibv_create_cq(
                context,
                config.entries as c_int,
                ptr::null_mut(),
                ptr::null_mut(),
                0,
            )
        };
        if queue.is_null() {
            return Err((errno_or(libc::EIO), stage));
        }
    }
    let mut attributes = ibv::ibv_qp_init_attr {
        qp_context: ptr::null_mut(),
        send_cq: r.send,
        recv_cq: r.receive,
        srq: ptr::null_mut(),
        cap: ibv::ibv_qp_cap {
            max_send_wr: config.work_requests,
            max_recv_wr: config.work_requests,
            max_send_sge: 1,
            max_recv_sge: 1,
            max_inline_data: 0,
        },
        qp_type: ibv::IBV_QPT_UC,
        sq_sig_all: 0,
    };
    // SAFETY: the group's live PD and completion queues; librdma writes the
    // capacity it granted back into the exclusive attributes.
    r.qp = unsafe { ibv::ibv_create_qp(r.pd, &mut attributes) };
    if r.qp.is_null() {
        return Err((errno_or(libc::EIO), 7));
    }
    let mut capacity = (attributes.cap.max_send_wr, attributes.cap.max_recv_wr);
    if config.verify_capacity {
        let mut current = MaybeUninit::<ibv::ibv_qp_attr>::zeroed();
        let mut initial = MaybeUninit::<ibv::ibv_qp_init_attr>::zeroed();
        // SAFETY: the live queue pair and exclusive records.
        let error = unsafe {
            ibv::ibv_query_qp(
                r.qp,
                current.as_mut_ptr(),
                ibv::IBV_QP_CAP as c_int,
                initial.as_mut_ptr(),
            )
        };
        // SAFETY: integer and pointer members, zeroed and then filled by the
        // query; zero is valid for each.
        let initial = unsafe { initial.assume_init() };
        capacity = (initial.cap.max_send_wr, initial.cap.max_recv_wr);
        if error != 0 {
            return Err((if error > 0 { error } else { libc::EIO }, 8));
        }
        if capacity.0 < config.work_requests || capacity.1 < config.work_requests {
            return Err((libc::EIO, 8));
        }
    }
    // SAFETY: an all-integer record, for which zero is valid.
    let mut init = unsafe { MaybeUninit::<ibv::ibv_qp_attr>::zeroed().assume_init() };
    init.qp_state = ibv::IBV_QPS_INIT;
    init.pkey_index = 0;
    init.port_num = PORT;
    init.qp_access_flags = 0;
    // SAFETY: the new queue pair has no posted work and its dependencies are live.
    let error = unsafe {
        ibv::ibv_modify_qp(
            r.qp,
            &mut init,
            (ibv::IBV_QP_STATE
                | ibv::IBV_QP_PKEY_INDEX
                | ibv::IBV_QP_PORT
                | ibv::IBV_QP_ACCESS_FLAGS) as c_int,
        )
    };
    if error != 0 {
        return Err((if error > 0 { error } else { libc::EIO }, 9));
    }
    Ok(capacity)
}
