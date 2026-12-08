//! The Thunderbolt RDMA inventory, the share server's route list, the
//! device selection that queue-pair setup makes, and the device the peer
//! proof and the route probe open, over devices this binary makes up. It
//! defines librdma's ibv_get_device_list, ibv_free_device_list,
//! ibv_get_device_name, ibv_open_device, ibv_close_device, ibv_query_port,
//! ibv_query_gid and ibv_alloc_pd, so the static linker binds the core's calls
//! to these definitions rather than librdma's, and no case reaches a real
//! device. Its protection domain allocation fails, so setup stops right after
//! selection. A context whose close fails stays with the process-wide resource
//! owner until a reap closes it, so the cases run in order on one thread, each
//! starting with nothing retained.
use errno::{Errno, errno, set_errno};
use std::{
    cell::RefCell,
    ffi::{CStr, CString, c_char, c_int, c_uint, c_void},
    io::Read,
    mem,
    os::fd::FromRawFd,
    ptr,
};

use rotorfs_core::{
    ibv::{self, ibv_context, ibv_device, ibv_gid, ibv_port_attr, verbs_context},
    protocol,
};

#[allow(dead_code, unused_imports)]
#[path = "../src/big_endian.rs"]
mod big_endian;
use big_endian::u32_at;

unsafe extern "C" {
    fn TLActiveThunderboltRDMADevices(
        names: *mut c_char,
        name_bytes: usize,
        capacity: c_int,
    ) -> c_int;
    fn RotorFSCopyRDMARouteList(arrival: *const c_char, list: *mut u8) -> c_int;
    fn RotorFSSetFolderPortsOff(devices: *const *const c_char, count: usize) -> c_int;
    fn RotorFSReapRDMAResources() -> Retirement;
    fn RotorFSCreateEndpoint(config: *const Config) -> Setup;
    fn RotorFSPeerProofRun(config: *const ProofConfig, failure: *mut c_char, bytes: usize)
    -> c_int;
    fn RotorFSRouteProbeRun(
        config: *const ProbeConfig,
        failure: *mut c_char,
        bytes: usize,
    ) -> c_int;
}
/// `resources::Retirement`.
#[repr(C)]
struct Retirement {
    remaining: usize,
    error: c_int,
    stage: c_uint,
}

/// `endpoint::NativeConfig`.
#[repr(C)]
struct Config {
    name: *const c_char,
    gid: *const u8,
    slab_bytes: usize,
    data_bytes: usize,
    work_requests: u32,
    entries: u32,
}
/// `endpoint::Setup`, whose created record starts with the owner, its eight
/// borrowed aliases and the slab's two lengths.
#[repr(C)]
struct Setup {
    owner: *mut c_void,
    view: [*mut c_void; 8],
    lengths: [usize; 2],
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
/// `RotorFSPeerProofConfig`, with every callback, the channel table's
/// included, one that a run that stops at its device never calls.
#[repr(C)]
struct ProofConfig {
    device: *const c_char,
    transaction: [u8; 16],
    trust: [u8; 16],
    challenge: [u8; 32],
    server: bool,
    events: c_int,
    channel_io: *const [Unused; 12],
    channel: *mut c_void,
    stop: *const c_int,
    context: *mut c_void,
    local_certificate: Unused,
}
/// `RotorFSRouteProbeConfig`, likewise.
#[repr(C)]
struct ProbeConfig {
    address: *const c_char,
    port: u16,
    device: *const c_char,
    peer_fingerprint: *const c_char,
    trust: [u8; 16],
    share: [u8; 16],
    events: c_int,
    channel_io: *const [Unused; 12],
    context: *mut c_void,
    connect: Unused,
    stop: *const c_int,
}
type Unused = unsafe extern "C" fn();
unsafe extern "C" fn unused() {
    panic!("a run that stops at its device reaches no channel")
}
const _: () = assert!(size_of::<ProofConfig>() == 120);
const _: () = assert!(size_of::<ProbeConfig>() == 104);
const _: () = assert!(size_of::<Config>() == 40);
const _: () = assert!(size_of::<Setup>() == 168);

/// How a made-up device's context answers ibv_query_port.
#[derive(Clone, Copy, PartialEq)]
enum Shape {
    /// A plain ibv_context: the exported compatibility entry answers.
    Compat,
    /// The last member of a verbs_context whose own query_port answers.
    Extended,
    /// An extended context whose sz falls one byte short of the record.
    Short,
    /// An extended context with no query_port of its own.
    Unset,
}
#[derive(Clone)]
struct Device {
    name: Option<CString>,
    transport: u32,
    active: bool,
    gid: [u8; 16],
    shape: Shape,
    /// ibv_open_device fails and leaves this errno.
    open_error: Option<c_int>,
    /// ibv_query_port fails and leaves this errno.
    query_error: Option<c_int>,
    gid_fails: bool,
}
fn device(name: &str, active: bool, last: u8) -> Device {
    let mut gid = [0; 16];
    gid[0] = 0xfe;
    gid[1] = 0x80;
    gid[15] = last;
    Device {
        name: Some(CString::new(name).unwrap()),
        transport: ibv::IBV_TRANSPORT_THUNDERBOLT,
        active,
        gid,
        shape: Shape::Compat,
        open_error: None,
        query_error: None,
        gid_fails: false,
    }
}

/// The made-up devices and what the definitions below observed.
#[derive(Default)]
struct World {
    devices: Vec<Device>,
    /// ibv_get_device_list fails and leaves this errno.
    list_error: Option<c_int>,
    /// ibv_close_device's result, and the errno it leaves.
    close_result: c_int,
    close_errno: c_int,
    records: Vec<ibv_device>,
    list: Vec<*mut ibv_device>,
    contexts: Vec<verbs_context>,
    lists_requested: u32,
    lists_out: i32,
    opens: u32,
    open_contexts: i32,
    closes: u32,
    compat_queries: u32,
    extended_queries: u32,
    /// The device whose context reached ibv_alloc_pd.
    allocated: Option<usize>,
}
thread_local! {
    static WORLD: RefCell<World> = RefCell::new(World::default());
}
fn set(devices: Vec<Device>) {
    WORLD.with_borrow_mut(|w| {
        *w = World {
            devices,
            ..World::default()
        }
    });
}
fn world<T>(f: impl FnOnce(&mut World) -> T) -> T {
    WORLD.with_borrow_mut(f)
}
fn index_of_device(w: &World, device: *mut ibv_device) -> usize {
    w.records
        .iter()
        .position(|r| ptr::eq(r, device))
        .expect("a made-up device")
}
fn index_of_context(w: &World, context: *mut ibv_context) -> usize {
    w.contexts
        .iter()
        .position(|r| ptr::eq(&r.context, context))
        .expect("a made-up context")
}
fn answer(w: &World, index: usize, attributes: *mut ibv_port_attr) -> c_int {
    let device = &w.devices[index];
    if let Some(error) = device.query_error {
        set_errno(Errno(error));
        return -1;
    }
    // SAFETY: the caller's writable record.
    unsafe {
        (*attributes).state = if device.active {
            ibv::IBV_PORT_ACTIVE
        } else {
            1 // IBV_PORT_DOWN
        };
    }
    0
}
/// A provider's own port query, given the size of the record.
unsafe extern "C" fn extended_query(
    context: *mut ibv_context,
    port: u8,
    attributes: *mut ibv_port_attr,
    size: usize,
) -> c_int {
    assert_eq!((port, size), (1, size_of::<ibv_port_attr>()));
    world(|w| {
        w.extended_queries += 1;
        answer(w, index_of_context(w, context), attributes)
    })
}

/// # Safety
/// ibv_get_device_list's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_get_device_list(count: *mut c_int) -> *mut *mut ibv_device {
    world(|w| {
        w.lists_requested += 1;
        if let Some(error) = w.list_error {
            set_errno(Errno(error));
            return ptr::null_mut();
        }
        w.records = w
            .devices
            .iter()
            .map(|d| {
                // SAFETY: an all-integer and pointer record; zero is valid.
                let mut record: ibv_device = unsafe { mem::zeroed() };
                record.transport_type = d.transport;
                record
            })
            .collect();
        w.contexts = w
            .devices
            .iter()
            .map(|d| {
                // SAFETY: an all-integer and pointer record; zero is valid.
                let mut record: verbs_context = unsafe { mem::zeroed() };
                if d.shape != Shape::Compat {
                    record.context.abi_compat =
                        ptr::without_provenance_mut(ibv::VERBS_ABI_IS_EXTENDED);
                    record.sz = size_of::<verbs_context>() - usize::from(d.shape == Shape::Short);
                    if d.shape != Shape::Unset {
                        record.query_port = Some(extended_query);
                    }
                }
                record
            })
            .collect();
        w.list = w.records.iter_mut().map(ptr::from_mut).collect();
        w.list.push(ptr::null_mut());
        w.lists_out += 1;
        // SAFETY: the caller's count output.
        unsafe { *count = w.devices.len() as c_int };
        w.list.as_mut_ptr()
    })
}
/// # Safety
/// ibv_free_device_list's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_free_device_list(list: *mut *mut ibv_device) {
    world(|w| {
        assert!(
            ptr::eq(list, w.list.as_ptr()),
            "a list this binary handed out"
        );
        w.lists_out -= 1;
    });
}
/// # Safety
/// ibv_get_device_name's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_get_device_name(device: *mut ibv_device) -> *const c_char {
    world(|w| {
        let index = index_of_device(w, device);
        w.devices[index]
            .name
            .as_ref()
            .map_or(ptr::null(), |name| name.as_ptr())
    })
}
/// # Safety
/// ibv_open_device's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_open_device(device: *mut ibv_device) -> *mut ibv_context {
    world(|w| {
        let index = index_of_device(w, device);
        if let Some(error) = w.devices[index].open_error {
            set_errno(Errno(error));
            return ptr::null_mut();
        }
        w.opens += 1;
        w.open_contexts += 1;
        ptr::from_mut(&mut w.contexts[index].context)
    })
}
/// # Safety
/// ibv_close_device's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_close_device(context: *mut ibv_context) -> c_int {
    world(|w| {
        index_of_context(w, context);
        w.closes += 1;
        set_errno(Errno(w.close_errno));
        if w.close_result == 0 {
            w.open_contexts -= 1;
        }
        w.close_result
    })
}
/// The exported compatibility entry, which the SDK's macro reaches with a
/// zeroed record.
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
    // SAFETY: the caller's record, readable as bytes.
    let bytes =
        unsafe { std::slice::from_raw_parts(attributes.cast::<u8>(), size_of::<ibv_port_attr>()) };
    assert!(bytes.iter().all(|&b| b == 0), "a zeroed record");
    world(|w| {
        w.compat_queries += 1;
        answer(w, index_of_context(w, context), attributes)
    })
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
        let device = &w.devices[index_of_context(w, context)];
        if device.gid_fails {
            return -1;
        }
        // SAFETY: the caller's writable GID.
        unsafe { (*gid).raw = device.gid };
        0
    })
}

/// The made-up devices' protection domain fails, after noting the device.
///
/// # Safety
/// ibv_alloc_pd's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ibv_alloc_pd(context: *mut ibv_context) -> *mut c_void {
    world(|w| {
        assert_eq!(w.allocated, None, "one allocation per setup");
        w.allocated = Some(index_of_context(w, context));
    });
    set_errno(Errno(libc::ENOMEM));
    ptr::null_mut()
}

const NAME: usize = 32;
type Fault = fn(&mut World);
/// The inventory's result and the names it wrote, with capacity for three.
fn inventory(capacity: c_int) -> (c_int, Vec<String>) {
    let mut names = [[0xaa_u8; NAME]; 3];
    // SAFETY: three slots of NAME bytes.
    let count =
        unsafe { TLActiveThunderboltRDMADevices(names.as_mut_ptr().cast(), NAME, capacity) };
    let written = names[..count.max(0) as usize]
        .iter()
        .map(|slot| {
            let end = slot.iter().position(|&b| b == 0).unwrap();
            // strlcpy's copy: the name and its NUL, the rest untouched.
            assert!(slot[end + 1..].iter().all(|&b| b == 0xaa));
            String::from_utf8(slot[..end].to_vec()).unwrap()
        })
        .collect();
    (count, written)
}
/// The device list is freed, and every context opened is closed once a reap
/// retries any close that failed.
fn released() {
    // SAFETY: an exported call with no input.
    assert_eq!(unsafe { RotorFSReapRDMAResources() }.remaining, 0);
    world(|w| assert_eq!((w.lists_out, w.open_contexts), (0, 0)));
}
fn three() -> Vec<Device> {
    vec![
        device("rdma_en2", false, 3),
        device("rdma_en6", true, 2),
        device("rdma_en7", true, 1),
    ]
}

/// Active Thunderbolt devices only, in list order; a device on another
/// transport is never opened.
fn inventory_lists_active_thunderbolt_devices() {
    let mut devices = three();
    devices.insert(
        1,
        Device {
            transport: 0, // IBV_TRANSPORT_IB
            ..device("mlx5_0", true, 9)
        },
    );
    set(devices);
    assert_eq!(
        inventory(3),
        (2, vec!["rdma_en6".to_string(), "rdma_en7".to_string()])
    );
    world(|w| assert_eq!((w.lists_requested, w.opens, w.closes), (1, 3, 3)));
    released();
    set(three());
    assert_eq!(inventory(2).0, 2);
    set(vec![device("rdma_en2", false, 3)]);
    assert_eq!(inventory(0), (0, vec![]));
    released();
}
/// A port query's errno survives the close that follows it, and a query
/// that sets none fails with EIO.
fn inventory_query_error_survives_close() {
    set(three());
    assert_eq!(inventory(3).0, 2);
    for (query, expected) in [(libc::EACCES, libc::EACCES), (0, libc::EIO)] {
        set(three());
        world(|w| {
            w.close_errno = libc::EBADF;
            for d in &mut w.devices {
                d.query_error = Some(query);
            }
        });
        assert_eq!(inventory(3).0, -1);
        assert_eq!(errno().0, expected);
        world(|w| assert_eq!(w.opens, 1));
        released();
    }
}
/// Each failure fails the whole inventory with its errno and releases
/// what it opened.
fn inventory_failures() {
    set(three());
    for (names, bytes, capacity) in [(false, NAME, 3), (true, 0, 3), (true, NAME, -1)] {
        let mut storage = [0 as c_char; NAME];
        let pointer = if names {
            storage.as_mut_ptr()
        } else {
            ptr::null_mut()
        };
        // SAFETY: a valid or null slot; the inventory checks before writing.
        let result = unsafe { TLActiveThunderboltRDMADevices(pointer, bytes, capacity) };
        assert_eq!(result, -1);
        assert_eq!(errno().0, libc::EINVAL);
    }
    world(|w| assert_eq!(w.lists_requested, 0));

    let cases: [(Fault, c_int); 6] = [
        (|w| w.list_error = Some(libc::ENOSYS), libc::ENOSYS),
        (|w| w.devices[1].name = None, libc::ENAMETOOLONG),
        (
            |w| w.devices[1].name = Some(CString::new("n".repeat(NAME)).unwrap()),
            libc::ENAMETOOLONG,
        ),
        (
            |w| w.devices[1].open_error = Some(libc::ENODEV),
            libc::ENODEV,
        ),
        (|w| w.devices[1].open_error = Some(0), libc::EIO),
        (|w| w.devices[0].active = true, libc::E2BIG),
    ];
    for (fault, expected) in cases {
        set(three());
        world(fault);
        assert_eq!(inventory(2).0, -1);
        assert_eq!(errno().0, expected);
        released();
    }
    // The longest name that fits, with its NUL.
    set(three());
    world(|w| w.devices[1].name = Some(CString::new("n".repeat(NAME - 1)).unwrap()));
    assert_eq!(inventory(3).1[0], "n".repeat(NAME - 1));
    released();
}
/// Runs `f` with stderr sent to a pipe, and returns what it wrote there. A
/// panic in `f` reports into the pipe, so `f` asserts nothing itself.
fn stderr_of(f: impl FnOnce()) -> String {
    /// Puts the saved stderr back, even when `f` panics.
    struct Restore(c_int);
    impl Drop for Restore {
        fn drop(&mut self) {
            // SAFETY: the saved descriptor, duplicated back over stderr.
            unsafe {
                libc::dup2(self.0, libc::STDERR_FILENO);
                libc::close(self.0);
            }
        }
    }
    let mut ends = [0; 2];
    // SAFETY: two writable descriptors, then stderr duplicated aside and
    // replaced by the pipe's write end, whose own descriptor is closed.
    let saved = unsafe {
        assert_eq!(libc::pipe(ends.as_mut_ptr()), 0);
        let saved = libc::dup(libc::STDERR_FILENO);
        assert!(saved >= 0);
        assert_eq!(
            libc::dup2(ends[1], libc::STDERR_FILENO),
            libc::STDERR_FILENO
        );
        libc::close(ends[1]);
        saved
    };
    {
        let _restore = Restore(saved);
        f();
    }
    // SAFETY: the pipe's read end, owned here; its write end is closed, so
    // the read ends at what `f` wrote.
    let mut reader = unsafe { std::fs::File::from_raw_fd(ends[0]) };
    let mut text = String::new();
    reader.read_to_string(&mut text).unwrap();
    text
}
/// A context whose close fails stays with the resource owner, which keeps
/// fencing new RDMA setup until a reap closes it, and names its stage and
/// error on stderr; errno survives the close.
fn inventory_retains_a_failed_close() {
    set(three());
    world(|w| (w.close_result, w.close_errno) = (libc::EBUSY, libc::EBADF));
    let (mut count, mut error) = (0, 0);
    let written = stderr_of(|| {
        set_errno(Errno(libc::ENOSPC));
        count = inventory(3).0;
        error = errno().0;
    });
    assert_eq!((count, error), (2, libc::ENOSPC));
    assert_eq!(
        written,
        "RDMA teardown retained resources at stage 6 (error 16)\n".repeat(3)
    );
    // SAFETY: an exported call with no input.
    let pending = unsafe { RotorFSReapRDMAResources() };
    assert_eq!(
        (pending.remaining, pending.error, pending.stage),
        (3, libc::EBUSY, 6)
    );
    world(|w| w.close_result = 0);
    released();
    world(|w| assert_eq!(w.closes, 3 + 3 + 3));
}
/// The port query follows the SDK's ibv_query_port macro: an extended
/// context whose sz covers the record answers through its own query, and
/// any other context through the zeroed compatibility entry.
fn query_port_follows_the_sdk_macro() {
    for (shape, extended) in [
        (Shape::Compat, false),
        (Shape::Extended, true),
        (Shape::Short, false),
        (Shape::Unset, false),
    ] {
        set(three());
        world(|w| w.devices.iter_mut().for_each(|d| d.shape = shape));
        assert_eq!(inventory(3).0, 2);
        world(|w| {
            assert_eq!(
                (w.extended_queries, w.compat_queries),
                if extended { (3, 0) } else { (0, 3) }
            )
        });
        released();
    }
}

const ROUTES: usize = protocol::TLShareMaximumRDMARoutes as usize;
/// The route list for a query that arrived over `arrival`.
fn routes(
    arrival: Option<&CStr>,
) -> (c_int, [u8; size_of::<protocol::TLShareRDMARouteListWire>()]) {
    let mut list = [0x5a; size_of::<protocol::TLShareRDMARouteListWire>()];
    // SAFETY: a terminated name or null, and one route-list record.
    let result = unsafe {
        RotorFSCopyRDMARouteList(arrival.map_or(ptr::null(), CStr::as_ptr), list.as_mut_ptr())
    };
    (result, list)
}
/// The route list a client accepts: its header, valid GIDs in strictly
/// ascending order, and zero past the count.
fn valid(list: &[u8]) -> bool {
    let count = u32_at(list, 8) as usize;
    let gids: Vec<&[u8]> = list[16..].chunks(16).collect();
    u32_at(list, 0) as u64 == protocol::TLShareRDMARouteListMagic as u64
        && u32_at(list, 4) as u64 == protocol::TLShareProtocolVersion as u64
        && u32_at(list, 12) == 0
        && count <= ROUTES
        && gids[..count].iter().all(|gid| protocol::gid_valid(gid))
        && gids[..count].windows(2).all(|pair| pair[0] < pair[1])
        && gids[count..].iter().all(|gid| gid.iter().all(|&b| b == 0))
}
/// A query over a bridge, which does not say which member carried it, is
/// answered with every active port's GID, sorted and without duplicates,
/// whatever the device's transport or name; a device that cannot be opened
/// or queried is left out.
fn route_list_sorts_and_deduplicates() {
    set(three());
    let (result, list) = routes(Some(c"bridge0"));
    assert_eq!(result, 0);
    assert!(valid(&list));
    assert_eq!(u32_at(&list, 8), 2);
    world(|w| {
        assert_eq!(&list[16..32], &w.devices[2].gid);
        assert_eq!(&list[32..48], &w.devices[1].gid);
    });
    released();

    let mut devices = three();
    devices.extend([
        Device {
            transport: 0,
            ..device("mlx5_0", true, 1)
        },
        Device {
            open_error: Some(libc::ENODEV),
            ..device("rdma_en8", true, 4)
        },
        Device {
            query_error: Some(libc::EACCES),
            ..device("rdma_en9", true, 5)
        },
        Device {
            gid_fails: true,
            ..device("rdma_en10", true, 6)
        },
        Device {
            transport: 0,
            ..device("mlx5_1", true, 7)
        },
    ]);
    devices.push(Device {
        name: None,
        ..device("", true, 8)
    });
    set(devices);
    let (result, list) = routes(Some(c"bridge0"));
    assert_eq!((result, u32_at(&list, 8)), (0, 4));
    assert!(valid(&list));
    assert_eq!((list[63], list[79]), (7, 8));
    world(|w| assert_eq!((w.opens, w.closes), (8, 8)));
    released();
}
/// A query over a Thunderbolt port's interface, enN, is answered with the
/// GID of the server's port on that cable, the device rdma_enN, and only
/// that device is opened, whichever way its GID sorts against the other
/// active port's (rdma_en7's sorts first, rdma_en6's last). A port that is
/// not active, an interface with no device, an empty name and a query whose
/// interface the host could not name are answered with no route; the last
/// reads no device list at all.
fn route_list_names_the_port_on_the_querys_cable() {
    let mut devices = three();
    devices.push(Device {
        transport: 0,
        ..device("mlx5_0", true, 9)
    });
    for (arrival, index) in [(c"en7", 2), (c"en6", 1)] {
        set(devices.clone());
        let (result, list) = routes(Some(arrival));
        assert_eq!((result, u32_at(&list, 8)), (0, 1), "{arrival:?}");
        assert!(valid(&list));
        world(|w| {
            assert_eq!(&list[16..32], &w.devices[index].gid);
            assert_eq!((w.lists_requested, w.opens, w.closes), (1, 1, 1));
        });
        released();
    }
    for arrival in [c"en2", c"en9", c"", c"rdma_en7", c"bridge"] {
        set(devices.clone());
        let (result, list) = routes(Some(arrival));
        assert_eq!((result, u32_at(&list, 8)), (0, 0), "{arrival:?}");
        assert!(valid(&list));
        world(|w| {
            let opened = u32::from(arrival == c"en2");
            assert_eq!((w.lists_requested, w.opens), (1, opened));
        });
        released();
    }
    set(devices.clone());
    world(|w| w.devices[2].open_error = Some(libc::EACCES));
    let (result, list) = routes(Some(c"en7"));
    assert_eq!((result, u32_at(&list, 8)), (0, 0));
    released();
    set(devices);
    let (result, list) = routes(None);
    assert_eq!((result, u32_at(&list, 8)), (0, 0));
    assert!(valid(&list));
    world(|w| assert_eq!((w.lists_requested, w.opens), (0, 0)));
    released();
}
/// Names the ports that are off for folders.
fn ports_off(devices: &[&CStr]) -> c_int {
    let names: Vec<*const c_char> = devices.iter().map(|name| name.as_ptr()).collect();
    // SAFETY: as many terminated names as the count says, or none.
    unsafe { RotorFSSetFolderPortsOff(names.as_ptr(), names.len()) }
}
/// A port the user turned off for folders has no route in any list: not in
/// the list for a query over its own cable, which then names none, and not
/// in a bridge's, which names the other ports. The device inventory still
/// lists it, for discovery and pairing. Each call replaces the ports of the
/// call before, and one that names none turns every port on again. A count
/// with no names and a null name change nothing.
fn route_list_leaves_out_a_port_that_is_off() {
    assert_eq!(ports_off(&[c"rdma_en7"]), 0);
    set(three());
    let (result, list) = routes(Some(c"en7"));
    assert_eq!((result, u32_at(&list, 8)), (0, 0));
    assert!(valid(&list));
    // The port's device is not even opened.
    world(|w| assert_eq!((w.lists_requested, w.opens), (1, 0)));
    released();
    set(three());
    let (result, list) = routes(Some(c"en6"));
    assert_eq!((result, u32_at(&list, 8)), (0, 1));
    world(|w| assert_eq!(&list[16..32], &w.devices[1].gid));
    released();
    set(three());
    let (result, list) = routes(Some(c"bridge0"));
    assert_eq!((result, u32_at(&list, 8)), (0, 1));
    world(|w| assert_eq!(&list[16..32], &w.devices[1].gid));
    released();
    set(three());
    let (count, names) = inventory(3);
    assert_eq!(
        (count, names),
        (2, vec!["rdma_en6".into(), "rdma_en7".into()])
    );
    released();

    // The other port, in place of the first.
    assert_eq!(ports_off(&[c"rdma_en6"]), 0);
    set(three());
    let (result, list) = routes(Some(c"en7"));
    assert_eq!((result, u32_at(&list, 8)), (0, 1));
    world(|w| assert_eq!(&list[16..32], &w.devices[2].gid));
    released();
    set(three());
    assert_eq!(u32_at(&routes(Some(c"en6")).1, 8), 0);
    released();

    // A refused call leaves the ports as they were.
    // SAFETY: a count with no names.
    let refused = unsafe { RotorFSSetFolderPortsOff(ptr::null(), 1) };
    assert_eq!(refused, libc::EINVAL);
    let null: [*const c_char; 1] = [ptr::null()];
    // SAFETY: one readable pointer, which is null.
    let refused = unsafe { RotorFSSetFolderPortsOff(null.as_ptr(), 1) };
    assert_eq!(refused, libc::EINVAL);
    set(three());
    assert_eq!(u32_at(&routes(Some(c"en6")).1, 8), 0);
    released();

    assert_eq!(ports_off(&[]), 0);
    set(three());
    assert_eq!(u32_at(&routes(Some(c"en6")).1, 8), 1);
    released();
    set(three());
    assert_eq!(u32_at(&routes(Some(c"bridge0")).1, 8), 2);
    released();
}
/// A device list that cannot be read, an active GID that is not a route GID
/// and more distinct GIDs than the list holds fail the list with an errno.
fn route_list_failures() {
    set(three());
    world(|w| w.list_error = Some(libc::ENOSYS));
    let (result, list) = routes(Some(c"en7"));
    assert_eq!((result, errno().0), (-1, libc::ENOSYS));
    assert_eq!(
        (u32_at(&list, 0) as u64, u32_at(&list, 8)),
        (protocol::TLShareRDMARouteListMagic as u64, 0)
    );
    released();
    for gid in [[0; 16], [0xff; 16]] {
        set(three());
        world(|w| w.devices[2].gid = gid);
        assert_eq!(routes(Some(c"en7")).0, -1);
        assert_eq!(errno().0, libc::EINVAL);
        released();
    }
    set((0..=ROUTES as u8)
        .map(|n| device("rdma", true, n + 1))
        .collect());
    let (result, list) = routes(Some(c"bridge0"));
    assert_eq!((result, errno().0), (-1, libc::E2BIG));
    assert_eq!(u32_at(&list, 8) as usize, ROUTES);
    released();
    // SAFETY: a null list is refused before anything is written.
    let refused = unsafe { RotorFSCopyRDMARouteList(c"en7".as_ptr(), ptr::null_mut()) };
    assert_eq!(refused, -1);
    assert_eq!(errno().0, libc::EINVAL);
}

/// A route probe's setup: two frames, verified capacity.
fn setup(name: Option<&CStr>, gid: Option<&[u8; 16]>) -> Setup {
    let config = Config {
        name: name.map_or(ptr::null(), CStr::as_ptr),
        gid: gid.map_or(ptr::null(), |gid| gid.as_ptr()),
        slab_bytes: 2 * protocol::TLShareFrameBytes as usize,
        data_bytes: 2 * protocol::TLShareFrameBytes as usize,
        work_requests: 2,
        entries: 10,
    };
    // SAFETY: a complete record whose name and GID outlive the call.
    unsafe { RotorFSCreateEndpoint(&config) }
}
/// Setup stopped at the protection domain, after selecting `device`.
fn allocated(result: &Setup, device: usize) {
    assert!(result.owner.is_null());
    assert_eq!((result.error, result.stage), (libc::ENOMEM, 5));
    assert_eq!(
        (result.created_error, result.created_stage, result.retained),
        (libc::ENOMEM, 3, 0)
    );
    world(|w| assert_eq!(w.allocated, Some(device)));
}
/// No device or more than one matched, and nothing was allocated.
fn unselected(result: &Setup) {
    assert!(result.owner.is_null());
    assert_eq!((result.error, result.stage), (libc::ENODEV, 3));
    world(|w| assert_eq!(w.allocated, None));
}
/// An exact GID selects its own device whatever the others, inactive en2
/// included, carry; a name the GID's device does not carry, and a GID two
/// ports carry, select nothing. A name alone opens only that device.
fn setup_selects_the_exact_route() {
    let gid = |w: &World, index: usize| w.devices[index].gid;
    set(three());
    let en7 = world(|w| gid(w, 2));
    allocated(&setup(None, Some(&en7)), 2);
    released();
    set(three());
    unselected(&setup(Some(c"rdma_en6"), Some(&en7)));
    released();
    set(three());
    world(|w| w.devices[1].gid = en7);
    unselected(&setup(Some(c"rdma_en7"), Some(&en7)));
    released();
    set(three());
    allocated(&setup(Some(c"rdma_en7"), Some(&en7)), 2);
    released();
    set(three());
    allocated(&setup(Some(c"rdma_en6"), None), 1);
    world(|w| assert_eq!(w.opens, 1));
    released();
    for name in [c"rdma_en2", c"rdma_en9"] {
        set(three());
        unselected(&setup(Some(name), None));
        released();
    }
    set(three());
    world(|w| w.devices[1].gid = [0; 16]);
    unselected(&setup(Some(c"rdma_en6"), None));
    released();
    set(three());
    let result = setup(None, None);
    assert_eq!((result.error, result.stage), (libc::EINVAL, 4));
    world(|w| assert_eq!(w.lists_requested, 0));
}
/// A context whose close fails holds every later setup at EBUSY, before it
/// reads the device list, until a reap closes it; then setup reaches
/// allocation again.
fn failed_teardown_blocks_setup() {
    set(three());
    world(|w| w.close_result = libc::EBUSY);
    let en7 = world(|w| w.devices[2].gid);
    // Selection opens all three and closes the two it passes over; both
    // closes fail, so allocation stops at its gate and the selected context
    // is retained with them.
    let mut result = None;
    let written = stderr_of(|| result = Some(setup(None, Some(&en7))));
    assert_eq!(
        written,
        "RDMA teardown retained resources at stage 6 (error 16)\n".repeat(2)
    );
    let result = result.unwrap();
    assert_eq!((result.error, result.stage), (libc::EBUSY, 5));
    assert_eq!(
        (result.created_error, result.created_stage, result.retained),
        (libc::EBUSY, 0, 3)
    );
    let lists = world(|w| {
        assert_eq!(w.allocated, None);
        w.lists_requested
    });
    let result = setup(None, Some(&en7));
    assert_eq!((result.error, result.stage), (libc::EBUSY, 1));
    world(|w| assert_eq!((w.lists_requested, w.allocated), (lists, None)));
    world(|w| w.close_result = 0);
    // SAFETY: an exported call with no input.
    assert_eq!(unsafe { RotorFSReapRDMAResources() }.remaining, 0);
    allocated(&setup(None, Some(&en7)), 2);
    released();
}

static CHANNEL_IO: [Unused; 12] = [unused; 12];
/// A run's errno and failure text.
fn failure(run: impl FnOnce(*mut c_char, usize) -> c_int) -> (c_int, String) {
    let mut text = [0 as c_char; 256];
    let error = run(text.as_mut_ptr(), text.len());
    // SAFETY: the run terminated what it wrote.
    let text = unsafe { CStr::from_ptr(text.as_ptr()) };
    (error, text.to_str().unwrap().to_owned())
}
fn probe(device: &CStr) -> (c_int, String) {
    let config = ProbeConfig {
        address: c"169.254.20.1".as_ptr(),
        port: 19_820,
        device: device.as_ptr(),
        peer_fingerprint: c"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
            .as_ptr(),
        trust: [1; 16],
        share: [2; 16],
        events: 1,
        channel_io: &CHANNEL_IO,
        context: ptr::null_mut(),
        connect: unused,
        stop: ptr::null(),
    };
    // SAFETY: a complete configuration and the failure buffer.
    failure(|text, bytes| unsafe { RotorFSRouteProbeRun(&config, text, bytes) })
}
fn proof(device: &CStr) -> (c_int, String) {
    let config = ProofConfig {
        device: device.as_ptr(),
        transaction: [1; 16],
        trust: [2; 16],
        challenge: [3; 32],
        server: false,
        events: 1,
        channel_io: &CHANNEL_IO,
        channel: ptr::NonNull::dangling().as_ptr(),
        stop: ptr::null(),
        context: ptr::null_mut(),
        local_certificate: unused,
    };
    // SAFETY: as above.
    failure(|text, bytes| unsafe { RotorFSPeerProofRun(&config, text, bytes) })
}
/// The route probe and the peer proof open their endpoint on the exact
/// device they are given before they reach any channel: a run on an active
/// device gets as far as allocating on it, and one on a device whose port is
/// down selects nothing. Each names why on standard error and fails with
/// the step's errno, except that an allocation other than the queue pair's
/// that fails with ENOMEM fails the run with ENOBUFS: a run's ENOMEM is a
/// port with no queue pair to give, and nothing else.
fn helper_runs_open_the_named_device() {
    let not_opened = |error| {
        (
            error,
            "the local RDMA device could not be opened".to_owned(),
        )
    };
    let allocation = "RDMA allocation failed at stage 3 (error 12, retained 0)\n";
    set(three());
    let mut result = None;
    assert_eq!(stderr_of(|| result = Some(probe(c"rdma_en7"))), allocation);
    assert_eq!(result.take().unwrap(), not_opened(libc::ENOBUFS));
    world(|w| assert_eq!(w.allocated, Some(2)));
    released();
    set(three());
    let written = stderr_of(|| result = Some(probe(c"rdma_en2")));
    assert_eq!(written, "RDMA endpoint is not uniquely active: rdma_en2\n");
    assert_eq!(result.take().unwrap(), not_opened(libc::ENODEV));
    world(|w| assert_eq!(w.allocated, None));
    released();
    set(three());
    assert_eq!(stderr_of(|| result = Some(proof(c"rdma_en6"))), allocation);
    assert_eq!(result.take().unwrap(), not_opened(libc::ENOBUFS));
    world(|w| assert_eq!(w.allocated, Some(1)));
    released();
}

fn main() {
    let cases: [(&str, fn()); 12] = [
        (
            "inventory_lists_active_thunderbolt_devices",
            inventory_lists_active_thunderbolt_devices,
        ),
        (
            "inventory_query_error_survives_close",
            inventory_query_error_survives_close,
        ),
        ("inventory_failures", inventory_failures),
        (
            "inventory_retains_a_failed_close",
            inventory_retains_a_failed_close,
        ),
        (
            "query_port_follows_the_sdk_macro",
            query_port_follows_the_sdk_macro,
        ),
        (
            "route_list_sorts_and_deduplicates",
            route_list_sorts_and_deduplicates,
        ),
        (
            "route_list_names_the_port_on_the_querys_cable",
            route_list_names_the_port_on_the_querys_cable,
        ),
        (
            "route_list_leaves_out_a_port_that_is_off",
            route_list_leaves_out_a_port_that_is_off,
        ),
        ("route_list_failures", route_list_failures),
        (
            "setup_selects_the_exact_route",
            setup_selects_the_exact_route,
        ),
        ("failed_teardown_blocks_setup", failed_teardown_blocks_setup),
        (
            "helper_runs_open_the_named_device",
            helper_runs_open_the_named_device,
        ),
    ];
    for (name, case) in cases {
        case();
        println!("verbs inventory {name} ... ok");
    }
    println!("verbs inventory: {} cases passed", cases.len());
}
