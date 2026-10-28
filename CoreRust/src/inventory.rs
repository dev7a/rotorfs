//! The Thunderbolt RDMA devices whose port is active, for the Agent's
//! inventory, and the share server's route list: the GIDs of the active
//! ports a route-list query could have come through, which is the one port
//! on its cable, or every port for a query over a bridge. Both read
//! librdma's device list, query port 1 of each device they open, and retire
//! every context they open through the resource owner, which keeps a
//! context whose close fails until a later reap closes it.
use crate::{ibv, protocol, resources::Context};
use errno::{Errno, errno, set_errno};
use std::{
    ffi::{CStr, c_char, c_int},
    ptr,
};

const ROUTES: usize = protocol::TLShareMaximumRDMARoutes as usize;
const ROUTE_LIST: usize = size_of::<protocol::TLShareRDMARouteListWire>();
/// The route list's GIDs follow its magic, version, count and reserved words.
const ROUTE_GIDS: usize = 16;
const _: () = assert!(ROUTE_GIDS + ROUTES * 16 == ROUTE_LIST);

/// librdma's device list, freed when dropped.
struct Devices {
    list: *mut *mut ibv::ibv_device,
    count: usize,
}
impl Devices {
    /// None, with librdma's errno, when the list cannot be read.
    fn get() -> Option<Self> {
        let mut count = 0;
        // SAFETY: an exclusive count output; a list returned is this owner's.
        let list = unsafe { ibv::ibv_get_device_list(&mut count) };
        (!list.is_null()).then(|| Self {
            list,
            count: count.max(0) as usize,
        })
    }
    fn iter(&self) -> impl Iterator<Item = *mut ibv::ibv_device> + '_ {
        // SAFETY: the list holds `count` live devices until it is freed.
        (0..self.count).map(|index| unsafe { *self.list.add(index) })
    }
}
impl Drop for Devices {
    fn drop(&mut self) {
        // SAFETY: the list librdma returned, freed once; every context opened
        // from it is retired by then.
        unsafe { ibv::ibv_free_device_list(self.list) };
    }
}

/// # Safety
/// `names` is writable for `capacity` slots of `nameBytes` bytes each.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn TLActiveThunderboltRDMADevices(
    names: *mut c_char,
    name_bytes: usize,
    capacity: c_int,
) -> c_int {
    if names.is_null() || name_bytes == 0 || capacity < 0 {
        set_errno(Errno(libc::EINVAL));
        return -1;
    }
    let Some(devices) = Devices::get() else {
        return -1;
    };
    // SAFETY: the caller's storage contract, forwarded.
    let found = unsafe { active_thunderbolt(&devices, names, name_bytes, capacity as usize) };
    drop(devices);
    match found {
        Ok(found) => found as c_int,
        Err(error) => {
            set_errno(Errno(error));
            -1
        }
    }
}

/// # Safety
/// `names` is writable for `capacity` slots of `name_bytes` bytes each.
unsafe fn active_thunderbolt(
    devices: &Devices,
    names: *mut c_char,
    name_bytes: usize,
    capacity: usize,
) -> Result<usize, c_int> {
    // A Thunderbolt device this process cannot read is not proof that the
    // device is gone, so the whole inventory fails rather than reporting a
    // set a caller would read as authoritative.
    let mut found = 0;
    for device in devices.iter() {
        // SAFETY: a live device of the list.
        if unsafe { (*device).transport_type } != ibv::IBV_TRANSPORT_THUNDERBOLT {
            continue;
        }
        // SAFETY: the same live device; its name lives as long as the list.
        let name = unsafe { ibv::ibv_get_device_name(device) };
        // SAFETY: librdma's names are NUL-terminated.
        let name = (!name.is_null()).then(|| unsafe { CStr::from_ptr(name) });
        let Some(name) = name.filter(|name| name.count_bytes() < name_bytes) else {
            return Err(libc::ENAMETOOLONG);
        };
        // SAFETY: a live device of the list.
        let Some(context) = (unsafe { Context::open(device) }) else {
            let error = errno().0;
            return Err(if error != 0 { error } else { libc::EIO });
        };
        let port = context.port();
        drop(context);
        if port?.state != ibv::IBV_PORT_ACTIVE {
            continue;
        }
        if found == capacity {
            return Err(libc::E2BIG);
        }
        // SAFETY: slot `found` lies inside the caller's storage, and the name
        // and its NUL fit in it.
        unsafe {
            ptr::copy_nonoverlapping(
                name.as_ptr(),
                names.add(found * name_bytes),
                name.count_bytes() + 1,
            );
        }
        found += 1;
    }
    Ok(found)
}

/// Whether a route-list query that arrived over the interface `arrival`
/// could have come through the port of the RDMA device `device`. A
/// Thunderbolt port's interface and its RDMA device share a name, `enN` and
/// `rdma_enN`, and on a point-to-point cable the only GID a client's device
/// can prove is that of the server's port on the same cable: a query over
/// `enN` came through `rdma_enN` alone. A bridge (`bridgeN`) does not say
/// which member carried a query, so one over a bridge could have come
/// through any port. A query whose interface the host could not name came
/// through none.
pub(crate) fn carries(arrival: Option<&[u8]>, device: &[u8]) -> bool {
    match arrival {
        None => false,
        Some(name) if bridge(name) => true,
        Some(name) => !name.is_empty() && device.strip_prefix(b"rdma_") == Some(name),
    }
}
/// Whether `name` is a bridge's interface: `bridge` and its unit number.
fn bridge(name: &[u8]) -> bool {
    name.strip_prefix(b"bridge")
        .is_some_and(|unit| !unit.is_empty() && unit.iter().all(u8::is_ascii_digit))
}

/// Fills `list`, a TLShareRDMARouteListWire, with the route list a share
/// server answers a query that arrived over the interface `arrival` with: the
/// GID at index 1 of the device named "rdma_" and that interface's name when
/// its port 1 is active, the one port on that cable; every active port's for
/// a bridge ("bridgeN"), which does not say which member carried the query;
/// and none for a null `arrival`, an interface the host could not name
/// (carries). GIDs are in ascending byte order and without duplicates; a
/// device that cannot be opened or queried is left out. Returns 0, or -1 with
/// errno: EINVAL for no list or for an active GID that is not a route GID,
/// librdma's when the device list cannot be read, E2BIG for more than
/// TLShareMaximumRDMARoutes distinct GIDs. The share server's host calls it in
/// Rust; CoreRust/tests/verbs_inventory.rs calls it through its own
/// declaration.
///
/// # Safety
/// `arrival` is null or a terminated interface name; `list` is writable for
/// one route-list record.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSCopyRDMARouteList(arrival: *const c_char, list: *mut u8) -> c_int {
    if list.is_null() {
        set_errno(Errno(libc::EINVAL));
        return -1;
    }
    // SAFETY: the caller's terminated name, or null.
    let arrival = (!arrival.is_null()).then(|| unsafe { CStr::from_ptr(arrival) }.to_bytes());
    // SAFETY: the caller's exclusive record, which has no alignment.
    let list = unsafe { &mut *list.cast::<[u8; ROUTE_LIST]>() };
    *list = [0; ROUTE_LIST];
    list[0..4].copy_from_slice(&(protocol::TLShareRDMARouteListMagic as u32).to_be_bytes());
    list[4..8].copy_from_slice(&(protocol::TLShareProtocolVersion as u32).to_be_bytes());
    if arrival.is_none() {
        return 0;
    }
    let Some(devices) = Devices::get() else {
        return -1;
    };
    let mut result = Ok(());
    for device in devices.iter() {
        // SAFETY: a live device of the list; its name lives as long as the
        // list, and librdma's names are NUL-terminated.
        let name = unsafe { ibv::ibv_get_device_name(device) };
        // SAFETY: as above.
        let name = (!name.is_null()).then(|| unsafe { CStr::from_ptr(name) }.to_bytes());
        if !carries(arrival, name.unwrap_or_default()) {
            continue;
        }
        // SAFETY: a live device of the list.
        let Some(context) = (unsafe { Context::open(device) }) else {
            continue;
        };
        if !context
            .port()
            .is_ok_and(|port| port.state == ibv::IBV_PORT_ACTIVE)
        {
            continue;
        }
        let Some(gid) = context.gid() else {
            continue;
        };
        result = insert(list, &gid);
        drop(context);
        if result.is_err() {
            break;
        }
    }
    drop(devices);
    match result {
        Ok(()) => 0,
        Err(error) => {
            set_errno(Errno(error));
            -1
        }
    }
}

/// Adds `gid` to the list in ascending byte order unless the list holds it.
pub(crate) fn insert(list: &mut [u8; ROUTE_LIST], gid: &[u8; 16]) -> Result<(), c_int> {
    if !protocol::gid_valid(gid) {
        return Err(libc::EINVAL);
    }
    let count = u32::from_be_bytes(list[8..12].try_into().unwrap()) as usize;
    if count > ROUTES {
        return Err(libc::EPROTO);
    }
    let gids = &mut list[ROUTE_GIDS..];
    let at = |index: usize| index * 16..index * 16 + 16;
    let index = (0..count)
        .find(|&index| gids[at(index)] >= gid[..])
        .unwrap_or(count);
    if index < count && gids[at(index)] == gid[..] {
        return Ok(());
    }
    if count == ROUTES {
        return Err(libc::E2BIG);
    }
    gids.copy_within(index * 16..count * 16, index * 16 + 16);
    gids[at(index)].copy_from_slice(gid);
    list[8..12].copy_from_slice(&(count as u32 + 1).to_be_bytes());
    Ok(())
}
