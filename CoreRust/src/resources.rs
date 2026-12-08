//! The librdma resources one queue pair uses, created and exclusively owned
//! here: the device list and the context selected from it, a protection
//! domain, the zeroed slab and the memory region that registers it, a send
//! and a receive completion queue, and the queue pair, moved to INIT. The
//! link, proof and probe that an owner serves borrow these handles until
//! retirement; no borrower may survive that boundary.
//! Retirement destroys the queue pair first, since only its destruction proves
//! the device issues no more DMA into the slab, then each dependency in turn,
//! and frees the slab last. A destructor that fails keeps its resource and
//! everything after it in the process-wide retirement list, which a later reap
//! retries and which refuses new creation with EBUSY while it holds anything.
use crate::{ibv, protocol, slab::Slab};
use errno::{errno, set_errno};
use std::{
    ffi::{CStr, c_char, c_int, c_uint, c_void},
    io::{self, Write},
    mem::{self, MaybeUninit},
    os::fd::BorrowedFd,
    ptr,
    sync::{
        Mutex, PoisonError,
        atomic::{AtomicU32, Ordering},
    },
};

/// The port every queue pair uses, and the index of the GID it routes from.
pub(crate) const PORT: u8 = 1;
pub(crate) const GID_INDEX: c_int = 1;

/// One group's handles and its slab: owned by an `Owner`, borrowed as a
/// creation's view of them. Any may be null after a partial setup.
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
    /// The slab's length, and the leading part of it its data slots take
    /// (any control frames follow them).
    pub(crate) slab_bytes: usize,
    pub(crate) data_bytes: usize,
}
#[derive(Default)]
#[repr(C)]
pub struct Retirement {
    pub(crate) remaining: usize,
    pub(crate) error: c_int,
    pub(crate) stage: c_uint,
}
/// The most extents a group registers after its slab's first part
/// (`Owner::extend`).
pub(crate) const EXTENTS: usize = 26;
/// The key of each extent a group registered, by the extent's number: 0
/// for one it has not. A queue reads the key of the extent a post lies in
/// (queue.rs).
pub(crate) type Keys = [AtomicU32; EXTENTS];

/// One extent's memory region.
struct Extent(*mut ibv::ibv_mr);
// SAFETY: a handle librdma created, which its owner alone deregisters.
unsafe impl Send for Extent {}

/// The unique owner of one group of resources.
pub struct Owner {
    resources: Resources,
    /// The group's slab, when it is shared memory (slab.rs): `resources`
    /// names its mapping, and its length there is the part the group
    /// registered at its creation. A slab that is none is a posix_memalign
    /// allocation.
    shared: Option<Slab>,
    /// The memory regions of the extents registered since, in the order of
    /// their numbers. A leaf lock: its holder calls only librdma.
    extents: Mutex<Vec<Extent>>,
    keys: Keys,
}
// SAFETY: an owner holds its handles exclusively. Its borrowers stop before
// retirement takes it, and RETIRED serializes every release.
unsafe impl Send for Owner {}
static RETIRED: Mutex<Vec<Owner>> = Mutex::new(Vec::new());

impl Owner {
    /// # Safety
    /// Each non-null member is a live handle librdma created, or for the
    /// slab a posix_memalign allocation, that nothing else owns, and every
    /// borrower of it has stopped.
    pub(crate) unsafe fn new(resources: Resources) -> Self {
        // SAFETY: the caller's.
        unsafe { Self::with(resources, None) }
    }
    /// # Safety
    /// As `new`, but for the slab, which is `shared`'s mapping when it is
    /// given.
    pub(crate) unsafe fn with(resources: Resources, shared: Option<Slab>) -> Self {
        Self {
            resources,
            shared,
            extents: Mutex::new(Vec::new()),
            keys: [const { AtomicU32::new(0) }; EXTENTS],
        }
    }
    /// The read-only descriptor of the group's slab, when the slab is
    /// shared memory: it lives as long as the owner.
    pub(crate) fn slab_descriptor(&self) -> Option<BorrowedFd<'_>> {
        self.shared.as_ref().map(Slab::descriptor)
    }
    /// The whole length of the group's slab: of the shared memory object,
    /// or of the allocation.
    pub(crate) fn reserve(&self) -> usize {
        self.shared
            .as_ref()
            .map_or(self.resources.slab_bytes, Slab::bytes)
    }
    /// The keys of the group's extents, which live as long as the owner.
    pub(crate) fn keys(&self) -> &Keys {
        &self.keys
    }
    /// Registers the group's next extent: `bytes` of the slab, which follow
    /// what the group registered at its creation and the extents before
    /// this one, all of them of this length. The extent's number, whose key
    /// `keys` then holds. ENOSPC for a slab that is not shared memory, for
    /// an extent that ends past it, and past `EXTENTS` extents; else the
    /// errno of the registration, EIO when it set none. Only the thread
    /// that posts on the group's queue pair calls this.
    pub(crate) fn extend(&self, bytes: usize) -> Result<usize, c_int> {
        let mut extents = self.extents.lock().unwrap_or_else(PoisonError::into_inner);
        let number = extents.len();
        let r = &self.resources;
        let start = bytes
            .checked_mul(number)
            .and_then(|before| before.checked_add(r.slab_bytes));
        let fits = start
            .and_then(|start| start.checked_add(bytes))
            .is_some_and(|end| end <= self.reserve());
        let (Some(start), true, true, true) = (
            start,
            fits,
            self.shared.is_some(),
            number < EXTENTS && bytes != 0,
        ) else {
            return Err(libc::ENOSPC);
        };
        // SAFETY: the group's live PD and a part of its slab that nothing
        // registered. The owner deregisters the region before the slab's
        // mapping goes.
        let region = unsafe {
            ibv::ibv_reg_mr(
                r.pd,
                r.slab.cast::<u8>().add(start).cast(),
                bytes,
                ibv::IBV_ACCESS_LOCAL_WRITE as c_int,
            )
        };
        if region.is_null() {
            return Err(errno_or(libc::EIO));
        }
        // SAFETY: the region librdma just returned.
        self.keys[number].store(unsafe { (*region).lkey }, Ordering::Release);
        extents.push(Extent(region));
        Ok(number)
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
        let extents = self
            .extents
            .get_mut()
            .unwrap_or_else(PoisonError::into_inner);
        while let Some(extent) = extents.last_mut() {
            destroy(&mut extent.0, ibv::ibv_dereg_mr, 2)?;
            extents.pop();
        }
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
        if !r.slab.is_null() {
            // The queue pair is destroyed and the memory region
            // deregistered, so no device or CPU borrower remains. A shared
            // slab's mapping goes with it; any other is the owner's
            // posix_memalign allocation.
            if self.shared.take().is_none() {
                // SAFETY: as above.
                unsafe { libc::free(r.slab) };
            }
            r.slab = ptr::null_mut();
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
/// Consumes the unique owner, once every borrower stopped. Null is allowed.
/// A failed destruction moves ownership to retirement. The peer proof and
/// the route probe retire their endpoints with it, and
/// CoreRust/tests/verbs_resources.rs calls it through its own declaration.
///
/// # Safety
/// Owner is null or the unique live pointer returned by creation. All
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
    /// The work requests each queue of the queue pair holds: the queue
    /// pair's capacity is read back, and must be at least this.
    pub(crate) work_requests: u32,
    /// The entries each completion queue holds.
    pub(crate) entries: u32,
    /// Zero, or the length of the shared memory object the slab is the
    /// first part of (slab.rs), which another process can map: a link's.
    /// The rest of the object is room for the extents the group registers
    /// later (`Owner::extend`).
    pub(crate) reserve: usize,
}
impl Config<'_> {
    fn valid(&self) -> bool {
        (self.name.is_some() || self.gid.is_some())
            && self.gid.is_none_or(|gid| protocol::gid_valid(gid))
            && self.slab_bytes != 0
            && self.slab_bytes <= isize::MAX as usize
            && self.data_bytes <= self.slab_bytes
            && self.work_requests != 0
            && self.entries != 0
            && self.entries <= c_int::MAX as u32
            && (self.reserve == 0 || self.reserve >= self.slab_bytes)
    }
}
/// A creation's result: the owner and its borrowed aliases with the
/// capacity the queue pair reports, or the failed step.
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

/// A group under construction, and its slab when that is shared memory. An
/// early return retires what it acquired.
struct Acquiring(Resources, Option<Slab>);
impl Acquiring {
    /// The group as its owner, which takes it whole.
    fn take(&mut self) -> Owner {
        // SAFETY: the group's handles and its slab, acquired here and never
        // published.
        unsafe { Owner::with(mem::take(&mut self.0), self.1.take()) }
    }
}
impl Drop for Acquiring {
    fn drop(&mut self) {
        retire(self.take());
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
    let mut group = Acquiring(Resources::default(), None);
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
    let (send_wr, receive_wr) = match allocate(&mut group.0, &mut group.1, config) {
        Ok(capacity) => capacity,
        Err((error, stage)) => {
            let retained = retire(group.take()).remaining;
            return Err(Failure::Allocation {
                error,
                stage,
                retained,
            });
        }
    };
    // The complete group; its aliases are published below.
    let owner = Box::new(group.take());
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

/// Acquires the slab, protection domain, memory region, completion queues
/// and queue pair in dependency order, reads the queue pair's capacity back,
/// and moves it to INIT. Returns the capacity each queue reports,
/// or the errno and stage of the failed step: 0 a group awaiting its reap,
/// 1 slab, 3 PD, 4 MR, 5 send CQ, 6 receive CQ, 7 QP, 8 capacity, 9 INIT. No
/// step reports 2. A missing or negative errno is ENOMEM for the slab and EIO
/// for a verbs step.
fn allocate(
    r: &mut Resources,
    shared: &mut Option<Slab>,
    config: &Config,
) -> Result<(u32, u32), (c_int, c_uint)> {
    // A candidate retired during selection may have failed to close.
    if RotorFSReapRDMAResources().remaining != 0 {
        return Err((libc::EBUSY, 0));
    }
    let slab = if config.reserve != 0 {
        // A new object is zeros, and a registration is what first touches
        // the pages of the part it registers.
        let slab = Slab::create(config.reserve)
            .map_err(|error| (if error > 0 { error } else { libc::ENOMEM }, 1))?;
        shared.insert(slab).base()
    } else {
        // SAFETY: a query with no input.
        let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) } as usize;
        let mut slab = ptr::null_mut();
        // SAFETY: an exclusive output, the page size (a power of two and a
        // multiple of the pointer size) and a validated nonzero length.
        let error = unsafe { libc::posix_memalign(&mut slab, page, config.slab_bytes) };
        if error != 0 {
            return Err((if error > 0 { error } else { libc::ENOMEM }, 1));
        }
        // SAFETY: `slab_bytes` writable bytes the group now owns.
        unsafe { ptr::write_bytes(slab.cast::<u8>(), 0, config.slab_bytes) };
        slab
    };
    r.slab = slab;
    r.slab_bytes = config.slab_bytes;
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
    let capacity = (initial.cap.max_send_wr, initial.cap.max_recv_wr);
    if error != 0 {
        return Err((if error > 0 { error } else { libc::EIO }, 8));
    }
    if capacity.0 < config.work_requests || capacity.1 < config.work_requests {
        return Err((libc::EIO, 8));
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
