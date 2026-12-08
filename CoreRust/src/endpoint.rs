//! Endpoints for every RDMA path: links, peer proofs and route probes. The
//! resource module selects the device and creates and owns every handle,
//! leaving the queue pair in INIT. This module sizes each path's slab,
//! records the local peer, and moves the queue pair through RTR to RTS
//! toward the remote peer.
use crate::{
    big_endian::{put_u32, u16_at, u32_at},
    ibv, links, protocol, resources,
};
use std::{
    ffi::{CStr, c_char, c_int},
    mem, ptr,
};
const PEER_BYTES: usize = size_of::<protocol::TLRangePeerWire>();
/// A creation's result: the owner and its view, or the failed step, with the
/// local peer record a remote end connects to.
#[repr(C)]
pub struct Setup {
    pub(crate) created: resources::Created,
    pub(crate) peer: [u8; PEER_BYTES],
    /// The device's name, borrowed from the owner's device list.
    pub(crate) name: *const c_char,
    pub(crate) error: c_int,
    /// 1 prior retirement, 2 device list, 3 selection, 4 configuration,
    /// 5 allocation.
    pub(crate) stage: u32,
}
impl Default for Setup {
    fn default() -> Self {
        Self {
            created: resources::Created::default(),
            peer: [0; PEER_BYTES],
            name: ptr::null(),
            error: 0,
            stage: 0,
        }
    }
}
impl Setup {
    fn refused(error: c_int, stage: u32) -> Self {
        Self {
            error,
            stage,
            ..Self::default()
        }
    }
}
/// The stage of a creation at which librdma is asked for the queue pair
/// itself (resources.rs, `allocate`).
pub(crate) const QUEUE_PAIR_STAGE: u32 = 7;
/// Why an endpoint has no queue pair, from the creation that failed, for a
/// host that takes ENOMEM for a port with no queue pair to give. ENOMEM is
/// the device's refusal of the queue pair itself with ENOMEM, and nothing
/// else: a Thunderbolt port gives all the processes of a Mac a few queue
/// pairs between them, and that is how it says that they are taken. The
/// host tells this error from every other, keeps the folder on a slower
/// connection, and says why. Any other creation that reports ENOMEM, as for
/// a slab that could not be allocated, is ENOBUFS here. Any other error is
/// the creation's own.
pub(crate) fn creation_error(setup: &Setup) -> c_int {
    let step = &setup.created;
    if step.stage == QUEUE_PAIR_STAGE && step.error == libc::ENOMEM {
        libc::ENOMEM
    } else {
        elsewhere(setup.error)
    }
}
/// The error of a step that asked a device for no queue pair, for the same
/// host: such a step's ENOMEM is ENOBUFS, so that ENOMEM stays the port's
/// refusal alone (`creation_error`).
pub(crate) fn elsewhere(error: c_int) -> c_int {
    if error == libc::ENOMEM {
        libc::ENOBUFS
    } else {
        error
    }
}
/// The work requests each queue takes for the cells an end keeps posted:
/// one per ring frame of each receive, which covers its SENDs in flight too.
const CELL_WORK_REQUESTS: u32 = (protocol::TLShareCellBytes as u32)
    .div_ceil(protocol::TLRangeFrameBytes as u32)
    * protocol::TLShareCellReceiveDepth as u32;
/// The entries of each completion queue of a lane: eight more than the
/// receives it keeps posted.
const CELL_ENTRIES: u32 = protocol::TLShareCellReceiveDepth as u32 + 8;
const _: () =
    assert!(protocol::TLShareCellSendDepth as u32 <= protocol::TLShareCellReceiveDepth as u32);
/// A route proof's resources on the route `gid`, for an access query: two
/// frames, the proof's send and its receive, one work request and more for
/// each on either queue, and the queue pair's capacity read back.
fn proof_geometry(gid: &[u8; 16]) -> resources::Config<'_> {
    const DEPTH: u32 = 2;
    const SLAB: usize = protocol::TLShareFrameBytes as usize * DEPTH as usize;
    resources::Config {
        name: None,
        gid: Some(gid),
        slab_bytes: SLAB,
        data_bytes: SLAB,
        work_requests: (protocol::TLShareFrameBytes as u32)
            .div_ceil(protocol::TLRangeFrameBytes as u32)
            * DEPTH,
        entries: DEPTH + 8,
        reserve: 0,
    }
}
/// The resources of a queue pair that becomes a link, on the route `gid`: a
/// server lane's, and a link hello's. Its slab is all cell slots, the pool
/// of the link (links::SLOTS): the receives', a SEND depth's, the control
/// cells' and the prepared cells of the sessions the link serves, and the
/// cells of the folders mounted through it. The staging of a session's
/// reads is the session's own, outside the slab (server/connection.rs). The
/// slab is the link's, not a session's or a folder's: the queues carry the
/// same cells whatever the number of channels and whichever way they go.
/// Each queue takes one work request per ring frame of each receive the
/// lane keeps posted, which covers its SENDs in flight too, each completion
/// queue has eight more entries than those receives, and the queue pair's
/// capacity is read back.
fn server_geometry(gid: &[u8; 16]) -> resources::Config<'_> {
    const SLAB: usize = links::SLOTS * protocol::TLShareCellSlotBytes as usize;
    const _: () = assert!(SLAB == 41_779_200);
    resources::Config {
        name: None,
        gid: Some(gid),
        slab_bytes: SLAB,
        data_bytes: SLAB,
        work_requests: CELL_WORK_REQUESTS,
        entries: CELL_ENTRIES,
        // A folder's extension maps the slab of the link it is mounted
        // through, and each mounted folder adds an extent to it.
        reserve: SLAB + resources::EXTENTS * links::EXTENT,
    }
}
/// Creates the resources `config` describes and the local peer record: the
/// port's LID, the GID index, the queue pair's number, a random initial packet
/// sequence number below 0xffffff, and the GID.
fn open(config: &resources::Config) -> Result<Setup, resources::Failure> {
    let acquired = resources::create(config)?;
    // SAFETY: the new owner's live queue pair, which nothing else uses yet.
    let number = unsafe { (*acquired.created.view.qp).qp_num };
    // SAFETY: a call that takes only its bound.
    let sequence = unsafe { libc::arc4random_uniform(0x00ff_ffff) };
    let mut peer = [0; PEER_BYTES];
    put_u32(&mut peer, 0, protocol::TLRangePeerMagic as u32);
    put_u32(&mut peer, 4, protocol::TLRangeProtocolVersion as u32);
    peer[8..10].copy_from_slice(&acquired.lid.to_be_bytes());
    peer[10..12].copy_from_slice(&(resources::GID_INDEX as u16).to_be_bytes());
    put_u32(&mut peer, 12, number);
    put_u32(&mut peer, 16, sequence);
    peer[20..36].copy_from_slice(&acquired.gid);
    Ok(Setup {
        created: acquired.created,
        peer,
        name: acquired.name,
        ..Setup::default()
    })
}
/// A lane's endpoint, or the failure as a lane reports it: EIO for the
/// device list and for a verbs step, ENODEV for no unique device, and the
/// allocation's errno for the slab.
fn lane(config: resources::Config) -> Setup {
    open(&config).unwrap_or_else(|failure| {
        let error = match &failure {
            resources::Failure::List(_) => libc::EIO,
            resources::Failure::Allocation { stage, .. } if *stage >= 3 => libc::EIO,
            other => other.error(),
        };
        Setup {
            error,
            stage: failure.stage(),
            created: failure.created(),
            ..Setup::default()
        }
    })
}
/// A server lane's endpoint, or a route proof's for an access query. Server
/// selection binds the unique active GID; a durable device-name hint cannot
/// override that route.
pub(crate) fn create_server(gid: &[u8; 16], proof: bool) -> Setup {
    if resources::RotorFSReapRDMAResources().remaining != 0 {
        return Setup::refused(libc::EBUSY, 1);
    }
    lane(if proof {
        proof_geometry(gid)
    } else {
        server_geometry(gid)
    })
}
/// The resources of the end that makes a link, on the device `name`'s
/// route `gid`: those of the server's end of a link, so the two ends have
/// the same slab and the same queues.
fn link_geometry<'a>(name: &'a CStr, gid: &'a [u8; 16]) -> resources::Config<'a> {
    resources::Config {
        name: Some(name),
        ..server_geometry(gid)
    }
}
/// The endpoint of the end that makes a link, on the named device's route
/// `gid` (link_client.rs).
pub(crate) fn create_link(name: &CStr, gid: &[u8; 16]) -> Setup {
    if resources::RotorFSReapRDMAResources().remaining != 0 {
        return Setup::refused(libc::EBUSY, 1);
    }
    lane(link_geometry(name, gid))
}
/// A peer proof's or route probe's endpoint: `depth` slots of `message`
/// bytes on the device `name`, on its route `gid` when one is given. Every
/// slot is data; each queue takes one work request per frame of every slot,
/// and the queue pair's capacity is read back. A failure reports the step's
/// own errno, as RotorFSCreateEndpoint's does.
pub(crate) fn create_helper(
    name: &CStr,
    gid: Option<&[u8; 16]>,
    message: u32,
    depth: u32,
) -> Setup {
    match helper_geometry(name, gid, message, depth) {
        Some(config) => created(&config),
        None => Setup::refused(libc::EINVAL, 4),
    }
}
/// The resources create_helper asks for, or None when they overflow.
fn helper_geometry<'a>(
    name: &'a CStr,
    gid: Option<&'a [u8; 16]>,
    message: u32,
    depth: u32,
) -> Option<resources::Config<'a>> {
    let slab = (message as usize).checked_mul(depth as usize)?;
    let frames = message.div_ceil(protocol::TLRangeFrameBytes as u32);
    Some(resources::Config {
        name: Some(name),
        gid,
        slab_bytes: slab,
        data_bytes: slab,
        work_requests: frames.checked_mul(depth)?,
        entries: depth.checked_add(8)?,
        reserve: 0,
    })
}
/// The endpoint `config` describes, or the failed step with its own errno.
fn created(config: &resources::Config) -> Setup {
    open(config).unwrap_or_else(|failure| Setup {
        error: failure.error(),
        stage: failure.stage(),
        created: failure.created(),
        ..Setup::default()
    })
}
/// Why a queue pair did not connect.
#[derive(Debug, PartialEq)]
pub(crate) enum Refusal {
    /// The remote record is not a peer record this build speaks.
    Peer,
    /// librdma refused the move to RTR with this result.
    Receive(c_int),
    /// librdma refused the move to RTS with this result.
    Send(c_int),
}
impl Refusal {
    pub(crate) fn message(&self) -> &'static CStr {
        match self {
            Self::Peer => c"invalid RDMA peer metadata",
            Self::Receive(_) => c"QP transition to RTR failed",
            Self::Send(_) => c"QP transition to RTS failed",
        }
    }
    /// The errno a reader or server lane reports: EPROTO for the record and
    /// EIO for either transition.
    pub(crate) fn lane_error(&self) -> c_int {
        match self {
            Self::Peer => libc::EPROTO,
            _ => libc::EIO,
        }
    }
    /// EPROTO for the record, or the transition's own result, EIO when it
    /// is not a positive errno.
    pub(crate) fn error(&self) -> c_int {
        match *self {
            Self::Peer => libc::EPROTO,
            Self::Receive(error) | Self::Send(error) => {
                if error > 0 {
                    error
                } else {
                    libc::EIO
                }
            }
        }
    }
}
/// Moves a queue pair from INIT to RTR toward `peer`, then to RTS: the one
/// bring-up every lane, peer proof and route probe uses. RTR takes MTU 4096,
/// the peer's queue pair number and initial packet sequence number, and an
/// address over port 1 to the peer's LID with a global route from `local`'s
/// GID index to the peer's GID and a hop limit of 1. RTS takes `local`'s
/// initial packet sequence number. Every other attribute is zero.
///
/// # Safety
/// `qp` is a live queue pair in INIT, exclusively the caller's for the call,
/// with no posted work but the one receive a server-role peer proof posts.
pub(crate) unsafe fn connect(
    qp: *mut ibv::ibv_qp,
    local: &[u8; PEER_BYTES],
    peer: &[u8; PEER_BYTES],
) -> Result<(), Refusal> {
    if u32_at(peer, 0) as u64 != protocol::TLRangePeerMagic as u64
        || u32_at(peer, 4) as u64 != protocol::TLRangeProtocolVersion as u64
    {
        return Err(Refusal::Peer);
    }
    // SAFETY: an all-integer record, for which zero is valid.
    let mut receive: ibv::ibv_qp_attr = unsafe { mem::zeroed() };
    receive.qp_state = ibv::IBV_QPS_RTR;
    receive.path_mtu = ibv::IBV_MTU_4096;
    receive.rq_psn = u32_at(peer, 16);
    receive.dest_qp_num = u32_at(peer, 12);
    receive.ah_attr.dlid = u16_at(peer, 8);
    receive.ah_attr.is_global = 1;
    receive.ah_attr.port_num = resources::PORT;
    receive.ah_attr.grh.sgid_index = u16_at(local, 10) as u8;
    receive.ah_attr.grh.hop_limit = 1;
    receive.ah_attr.grh.dgid.raw.copy_from_slice(&peer[20..36]);
    // SAFETY: the caller's exclusive queue pair and a complete record that
    // librdma reads for the call.
    let error = unsafe {
        ibv::ibv_modify_qp(
            qp,
            &mut receive,
            (ibv::IBV_QP_STATE
                | ibv::IBV_QP_AV
                | ibv::IBV_QP_PATH_MTU
                | ibv::IBV_QP_DEST_QPN
                | ibv::IBV_QP_RQ_PSN) as c_int,
        )
    };
    if error != 0 {
        return Err(Refusal::Receive(error));
    }
    // SAFETY: an all-integer record, for which zero is valid.
    let mut send: ibv::ibv_qp_attr = unsafe { mem::zeroed() };
    send.qp_state = ibv::IBV_QPS_RTS;
    send.sq_psn = u32_at(local, 16);
    // SAFETY: the same queue pair, now in RTR.
    let error = unsafe {
        ibv::ibv_modify_qp(
            qp,
            &mut send,
            (ibv::IBV_QP_STATE | ibv::IBV_QP_SQ_PSN) as c_int,
        )
    };
    if error != 0 {
        return Err(Refusal::Send(error));
    }
    Ok(())
}
/// The geometry RotorFSCreateEndpoint takes.
#[repr(C)]
pub struct NativeConfig {
    name: *const c_char,
    gid: *const u8,
    slab_bytes: usize,
    data_bytes: usize,
    work_requests: u32,
    entries: u32,
}

/// An endpoint of the caller's geometry, created as create_helper's is, with
/// the failed step's own errno: librdma's for the device list, the step's for
/// allocation. Only tests call it, through their own declarations: the test
/// binaries that make up librdma's devices and resources
/// (CoreRust/tests/verbs_inventory.rs and verbs_resources.rs) create their
/// endpoints with it.
///
/// # Safety
/// `config` is null or a readable record whose name is null or terminated
/// and whose GID is null or 16 readable bytes, all borrowed for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSCreateEndpoint(config: *const NativeConfig) -> Setup {
    // SAFETY: the caller's record or null.
    let Some(native) = (unsafe { config.as_ref() }) else {
        return Setup::refused(libc::EINVAL, 4);
    };
    // SAFETY: the caller's terminated name, borrowed for the call.
    let name = (!native.name.is_null()).then(|| unsafe { CStr::from_ptr(native.name) });
    // SAFETY: the caller's 16-byte GID, which has no alignment.
    let gid = (!native.gid.is_null()).then(|| unsafe { &*native.gid.cast::<[u8; 16]>() });
    created(&resources::Config {
        name,
        gid,
        slab_bytes: native.slab_bytes,
        data_bytes: native.data_bytes,
        work_requests: native.work_requests,
        entries: native.entries,
        reserve: 0,
    })
}

#[cfg(test)]
#[path = "endpoint_tests.rs"]
pub(crate) mod tests;
