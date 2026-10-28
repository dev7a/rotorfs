//! Endpoints for every RDMA path: reader and server lanes, peer proofs and
//! route probes. The resource module selects the device and creates and owns
//! every handle, leaving the queue pair in INIT. This module sizes each path's
//! slab, records the local peer, moves the queue pair through RTR to RTS
//! toward the remote peer, and runs the client's nonce-bound route proof.
use crate::{
    big_endian::{put_u32, u16_at, u32_at},
    ibv, protocol, resources, verbs,
};
use std::{
    ffi::{CStr, c_char, c_int},
    mem, ptr, slice,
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
#[derive(Clone, Copy)]
enum Geometry {
    Reader,
    Server,
    Proof,
}
/// The resources `depth` slots of `slot` bytes take in `mode`'s layout, or
/// None when the geometry is empty or overflows.
fn geometry<'a>(
    name: Option<&'a CStr>,
    gid: &'a [u8; 16],
    slot: u32,
    depth: u32,
    mode: Geometry,
) -> Option<resources::Config<'a>> {
    if slot == 0 || depth == 0 {
        return None;
    }
    let banks = match mode {
        Geometry::Reader => crate::cache::TLRemoteReaderCacheBankCount as u64,
        Geometry::Server => crate::read::RotorFSReadBankCount as u64,
        Geometry::Proof => 1,
    } as usize;
    let data = (slot as usize)
        .checked_mul(depth as usize)?
        .checked_mul(banks)?;
    // Reader and server slabs end in two control frames: the uplink frame
    // (the client's send, the server's standing receive) and the downlink frame.
    let control = match mode {
        Geometry::Proof => 0,
        _ => 2 * protocol::TLShareControlFrameBytes as usize,
    };
    let staging = match mode {
        Geometry::Server => (protocol::TLSharePayloadBytes as usize).checked_mul(depth as usize)?,
        _ => 0,
    };
    let frames = slot.checked_add(protocol::TLRangeFrameBytes as u32 - 1)?
        / protocol::TLRangeFrameBytes as u32;
    Some(resources::Config {
        name,
        gid: Some(gid),
        slab_bytes: data.checked_add(control)?,
        data_bytes: data,
        staging_bytes: staging,
        work_requests: frames.checked_mul(depth)?,
        entries: depth.checked_add(8)?,
        verify_capacity: !matches!(mode, Geometry::Reader),
    })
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
/// buffer's errno for a buffer.
fn lane(config: Option<resources::Config>) -> Setup {
    let Some(config) = config else {
        return Setup::refused(libc::EINVAL, 4);
    };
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
/// A reader lane's endpoint on the named device's route `gid`: its cache
/// banks of `depth` slots of `slot` bytes, then the two control frames.
///
/// # Safety
/// `name` is null or terminated, borrowed for the call.
pub(crate) unsafe fn create(name: *const c_char, gid: &[u8; 16], slot: u32, depth: u32) -> Setup {
    if resources::RotorFSReapRDMAResources().remaining != 0 {
        return Setup::refused(libc::EBUSY, 1);
    }
    if name.is_null() {
        return Setup::refused(libc::EINVAL, 4);
    }
    // SAFETY: the caller's terminated name.
    let name = unsafe { CStr::from_ptr(name) };
    lane(geometry(Some(name), gid, slot, depth, Geometry::Reader))
}
/// A server lane's endpoint, or a route proof's for an access query. Server
/// selection binds the unique active GID; a durable device-name hint cannot
/// override that route.
pub(crate) fn create_server(gid: &[u8; 16], proof: bool) -> Setup {
    if resources::RotorFSReapRDMAResources().remaining != 0 {
        return Setup::refused(libc::EBUSY, 1);
    }
    lane(if proof {
        geometry(
            None,
            gid,
            protocol::TLShareFrameBytes as u32,
            2,
            Geometry::Proof,
        )
    } else {
        geometry(
            None,
            gid,
            protocol::TLShareSlotBytes as u32,
            protocol::TLShareDepth as u32,
            Geometry::Server,
        )
    })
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
        staging_bytes: 0,
        work_requests: frames.checked_mul(depth)?,
        entries: depth.checked_add(8)?,
        verify_capacity: true,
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
/// A route proof's result: zero, or the errno with its static diagnostic.
pub(crate) struct Outcome {
    pub(crate) error: c_int,
    /// Static storage; null on success.
    pub(crate) message: *const c_char,
}
fn failure(code: c_int, message: &'static CStr) -> Outcome {
    Outcome {
        error: code,
        message: message.as_ptr(),
    }
}
fn success() -> Outcome {
    Outcome {
        error: 0,
        message: ptr::null(),
    }
}
pub(crate) unsafe fn prove(
    context: *const verbs::Context,
    client: *const u8,
    server: *const u8,
    deadline: f64,
) -> Outcome {
    // SAFETY: live verbs context and immutable callbacks retained through proof and outstanding DMA.
    let r = unsafe { verbs::Runtime::new(context) };
    if client.is_null() || server.is_null() {
        return failure(libc::EINVAL, c"invalid RDMA proof GID storage");
    }
    // SAFETY: caller supplies two complete GIDs, immutable through proof callbacks.
    let (client, server) = unsafe {
        (
            slice::from_raw_parts(client, 16),
            slice::from_raw_parts(server, 16),
        )
    };
    let transfer = |bytes: *mut u8, length: usize, write: bool| {
        // SAFETY: caller retains fixed control and lends a valid range for this
        // synchronous transfer; no Rust slice crosses native I/O effects.
        unsafe {
            r.c.control.as_ref().map_or(libc::EINVAL, |control| {
                control.transfer(bytes, length, write, Some(deadline))
            })
        }
    };
    let mut challenge = [0u8; 80];
    // SAFETY: synchronous authenticated control read borrows this stack record only through return.
    let code = transfer(challenge.as_mut_ptr(), challenge.len(), false);
    if code != 0 {
        return failure(code, c"RDMA proof challenge failed");
    }
    if !protocol::rdma_proof(
        &challenge,
        protocol::TLShareRDMAProofChallenge as u32,
        None,
        client,
        server,
    ) {
        return failure(libc::EPROTO, c"invalid RDMA proof challenge");
    }
    let frame = protocol::TLRangeFrameBytes as usize;
    let Some(send) = r.range(0, 2 * frame, r.c.slab_bytes) else {
        return failure(libc::EINVAL, c"invalid RDMA proof frame storage");
    };
    // SAFETY: checked distinct frame ranges, idle new QP with no posted operations yet.
    let receive = unsafe { send.add(frame) };
    let mut response = challenge;
    put_u32(&mut response, 8, protocol::TLShareRDMAProofClient as u32);
    // SAFETY: exclusive idle ring; no Rust slice/reference survives the first post.
    unsafe {
        ptr::write_bytes(send, 0, 2 * frame);
        ptr::copy_nonoverlapping(response.as_ptr(), send, response.len());
    }
    let code = r.post(false, receive, frame as u32, 2);
    if code != 0 {
        return failure(code, c"RDMA route proof transfer failed");
    }
    let code = r.post(true, send, frame as u32, 1);
    if code != 0 {
        return failure(code, c"RDMA route proof transfer failed");
    }
    for (queue, opcode, id) in [
        (r.c.send, ibv::IBV_WC_SEND, 1),
        (r.c.receive, ibv::IBV_WC_RECV, 2),
    ] {
        // SAFETY: exclusive new QP, resources remain registered through validation or retirement.
        let code = unsafe { verbs::wait_proof(context, queue, opcode, id, deadline) };
        if code != 0 {
            return failure(code, c"RDMA route proof transfer failed");
        }
    }
    // SAFETY: exact successful receive completion proves full initialized frame and ended DMA.
    let received = unsafe { slice::from_raw_parts(receive, frame) };
    if !protocol::rdma_proof(
        &received[..80],
        protocol::TLShareRDMAProofServer as u32,
        Some(&challenge[16..48]),
        client,
        server,
    ) || !protocol::proof_padding(received)
    {
        return failure(libc::EPROTO, c"RDMA route proof response mismatch");
    }
    put_u32(&mut response, 8, protocol::TLShareRDMAProofConfirm as u32);
    let mut accepted = [0u8; 80];
    // SAFETY: separate owned stack records, synchronous control calls retain neither pointer.
    let code = transfer(response.as_mut_ptr(), response.len(), true);
    if code != 0 {
        return failure(code, c"RDMA route proof acceptance failed");
    }
    // SAFETY: writable accepted record borrowed through synchronous read only.
    let code = transfer(accepted.as_mut_ptr(), accepted.len(), false);
    if code != 0 {
        return failure(code, c"RDMA route proof acceptance failed");
    }
    if !protocol::rdma_proof(
        &accepted,
        protocol::TLShareRDMAProofAccepted as u32,
        Some(&challenge[16..48]),
        client,
        server,
    ) {
        return failure(libc::EPROTO, c"RDMA route proof acceptance mismatch");
    }
    success()
}

/// `RotorFSEndpointConfig`.
#[repr(C)]
pub struct NativeConfig {
    name: *const c_char,
    gid: *const u8,
    slab_bytes: usize,
    data_bytes: usize,
    staging_bytes: usize,
    work_requests: u32,
    entries: u32,
    verify_capacity: bool,
}

core_layout! {
    RotorFSEndpointSetup(Setup): size 184, align 8 {
        created: 0,
        peer: 128,
        name: 168,
        error: 176,
        stage: 180,
    }
    RotorFSEndpointConfig(NativeConfig): size 56, align 8 {
        name: 0,
        gid: 8,
        slabBytes = slab_bytes: 16,
        dataBytes = data_bytes: 24,
        stagingBytes = staging_bytes: 32,
        workRequests = work_requests: 40,
        entries: 44,
        verifyCapacity = verify_capacity: 48,
    }
}

/// An endpoint of the caller's geometry, created as create_helper's is, with
/// the failed step's own errno: librdma's for the device list, the step's for
/// allocation. The volume concurrency suite's made-up verbs
/// (Tests/RotorFSVolumeVerbs.swift) lay its readers' transports out with it.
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
        staging_bytes: native.staging_bytes,
        work_requests: native.work_requests,
        entries: native.entries,
        verify_capacity: native.verify_capacity,
    })
}

#[cfg(test)]
#[path = "endpoint_tests.rs"]
pub(crate) mod tests;
