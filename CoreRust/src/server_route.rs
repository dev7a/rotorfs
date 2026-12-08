//! Share route exchange and nonce-bound proof, for the share server and for
//! the route probe as its client. The channel's transfers borrow fixed
//! buffers; Rust posts and polls the endpoint's queue pair itself and owns
//! parsing, completion policy and every wire decision.
use crate::{big_endian::put_u32, endpoint, fence::Fence, ibv, protocol, queue, resources, verbs};
use std::{
    ffi::{c_int, c_void},
    ptr, slice,
};
/// The channel's transfers and its liveness check, each given the
/// connection's native pointer.
pub(crate) struct Io {
    pub(crate) read: unsafe extern "C" fn(*mut c_void, *mut u8, usize, f64) -> c_int,
    pub(crate) write: unsafe extern "C" fn(*mut c_void, *const u8, usize, f64) -> c_int,
    pub(crate) check: unsafe extern "C" fn(*mut c_void) -> c_int,
}
pub(crate) struct Context {
    pub(crate) native: *mut c_void,
    pub(crate) qp: *mut ibv::ibv_qp,
    /// The connection's verbs context, which names its queue (Runtime::direct).
    pub(crate) verbs: *const verbs::Context,
    pub(crate) local: [u8; size_of::<protocol::TLRangePeerWire>()],
}
pub(crate) struct Route<'a> {
    pub(crate) c: &'a Context,
    pub(crate) io: &'a Io,
    pub(crate) hello: &'a [u8; size_of::<protocol::TLShareHelloWire>()],
    pub(crate) deadline: f64,
    pub(crate) admission: Option<&'a dyn Fn() -> c_int>,
}
impl Route<'_> {
    fn read(&self, bytes: &mut [u8]) -> Result<(), c_int> {
        // SAFETY: initialized exclusive range is lent only to this synchronous TLS read.
        code(unsafe {
            (self.io.read)(
                self.c.native,
                bytes.as_mut_ptr(),
                bytes.len(),
                self.deadline,
            )
        })
    }
    fn write(&self, bytes: &[u8]) -> Result<(), c_int> {
        // SAFETY: immutable initialized range is lent only through synchronous TLS write.
        code(unsafe { (self.io.write)(self.c.native, bytes.as_ptr(), bytes.len(), self.deadline) })
    }
    fn valid(&self, wire: &[u8], role: u64, nonce: Option<&[u8]>) -> bool {
        protocol::rdma_proof(
            wire,
            role as u32,
            nonce,
            &self.hello[96..112],
            &self.hello[112..128],
        )
    }
    fn wait(&self, receive: bool, id: u64) -> Result<(), c_int> {
        // SAFETY: the connection exclusively owns proof QP/CQs and registered
        // frames through completion or subsequent failed-resource retirement.
        let r = unsafe { verbs::Runtime::direct(self.c.verbs) };
        let v = r.c;
        // SAFETY: same exclusive-QP contract; admission closure retains no buffers.
        code(unsafe {
            verbs::wait_proof_checked(
                &r,
                if receive { v.receive } else { v.send },
                if receive {
                    ibv::IBV_WC_RECV
                } else {
                    ibv::IBV_WC_SEND
                },
                id,
                self.deadline,
                || {
                    let error = self.admission.map_or(0, |check| check());
                    if error != 0 {
                        error
                    } else {
                        (self.io.check)(self.c.native)
                    }
                },
            )
        })
    }
    pub(crate) fn exchange(&self, server: bool) -> Result<(), c_int> {
        let mut local = self.c.local;
        let (local_gid, remote_gid) = if server {
            (&self.hello[112..128], &self.hello[96..112])
        } else {
            (&self.hello[96..112], &self.hello[112..128])
        };
        if local[20..36] != *local_gid {
            return Err(libc::EPROTO);
        }
        put_u32(&mut local, 0, protocol::TLSharePeerMagic as u32);
        put_u32(&mut local, 4, protocol::TLShareProtocolVersion as u32);
        let mut remote = [0; size_of::<protocol::TLSharePeerWire>()];
        self.write(&local)?;
        self.read(&mut remote)?;
        if u32::from_be_bytes(remote[0..4].try_into().unwrap()) as u64
            != protocol::TLSharePeerMagic as u64
            || u32::from_be_bytes(remote[4..8].try_into().unwrap()) as u64
                != protocol::TLShareProtocolVersion as u64
            || u16::from_be_bytes(remote[10..12].try_into().unwrap()) != 1
            || remote[20..36] != *remote_gid
        {
            return Err(libc::EPROTO);
        }
        put_u32(&mut remote, 0, protocol::TLRangePeerMagic as u32);
        put_u32(&mut remote, 4, protocol::TLRangeProtocolVersion as u32);
        if self.c.qp.is_null() {
            return Err(libc::EINVAL);
        }
        // SAFETY: both complete peer records and the connection's new queue
        // pair, in INIT with no posted work.
        unsafe { endpoint::connect(self.c.qp, &self.c.local, &remote) }
            .map_err(|refusal| refusal.lane_error())
    }
    pub(crate) fn prove(&self, server: bool, proof: &mut [u8; 80]) -> Result<(), c_int> {
        // SAFETY: live borrowed immutable context, naming the connection's
        // queue, retained throughout proof.
        let r = unsafe { verbs::Runtime::direct(self.c.verbs) };
        let frame = protocol::TLShareFrameBytes as usize;
        let receive = r.range(0, frame * 2, r.c.slab_bytes).ok_or(libc::EINVAL)?;
        // SAFETY: validated disjoint second registered frame.
        let send = unsafe { receive.add(frame) };
        let post_receive = |id| {
            // SAFETY: idle exclusively owned receive frame; no DMA has been posted.
            unsafe { ptr::write_bytes(receive, 0, frame) };
            code(r.post(false, receive, frame as u32, id))
        };
        let send_proof = |bytes: &[u8; 80], id| {
            // SAFETY: disjoint idle send frame, never reused before its CQ completion.
            unsafe {
                ptr::write_bytes(send, 0, frame);
                ptr::copy_nonoverlapping(bytes.as_ptr(), send, 80)
            };
            code(r.post(true, send, frame as u32, id))?;
            self.wait(false, id)
        };
        let check_receive = |role, nonce: &[u8]| {
            // SAFETY: caller awaited exact successful full-frame receive completion;
            // DMA is over and the frame remains immutable throughout validation.
            let bytes = unsafe { slice::from_raw_parts(receive, frame) };
            if !protocol::proof_padding(bytes) {
                return Err(libc::EPROTO);
            }
            if !self.valid(&bytes[..80], role, Some(nonce)) {
                return Err(libc::EACCES);
            }
            Ok(())
        };
        proof.fill(0);
        put_u32(proof, 0, protocol::TLShareRDMAProofMagic as u32);
        put_u32(proof, 4, protocol::TLShareRDMAProofVersion as u32);
        put_u32(proof, 8, protocol::TLShareRDMAProofChallenge as u32);
        proof[48..80].copy_from_slice(&self.hello[96..128]);
        let mut remote = [0; 80];
        if server {
            loop {
                // SAFETY: the system's random bytes fill the exclusive nonce only.
                unsafe { libc::arc4random_buf(proof[16..48].as_mut_ptr().cast(), 32) };
                if proof[16..48].iter().any(|v| *v != 0) {
                    break;
                }
            }
            post_receive(1)?;
            self.write(proof)?;
            self.wait(true, 1)?;
            check_receive(protocol::TLShareRDMAProofClient as u64, &proof[16..48])?;
            put_u32(proof, 8, protocol::TLShareRDMAProofServer as u32);
            send_proof(proof, 2)?;
            self.read(&mut remote)?;
            if !self.valid(
                &remote,
                protocol::TLShareRDMAProofConfirm as u64,
                Some(&proof[16..48]),
            ) {
                return Err(libc::EACCES);
            }
            return Ok(());
        }
        self.read(proof)?;
        if !self.valid(proof, protocol::TLShareRDMAProofChallenge as u64, None) {
            return Err(libc::EPROTO);
        }
        post_receive(2)?;
        put_u32(proof, 8, protocol::TLShareRDMAProofClient as u32);
        send_proof(proof, 1)?;
        self.wait(true, 2)?;
        check_receive(protocol::TLShareRDMAProofServer as u64, &proof[16..48])?;
        put_u32(proof, 8, protocol::TLShareRDMAProofConfirm as u32);
        self.write(proof)?;
        self.read(&mut remote)?;
        if !self.valid(
            &remote,
            protocol::TLShareRDMAProofAccepted as u64,
            Some(&proof[16..48]),
        ) {
            return Err(libc::EACCES);
        }
        Ok(())
    }
}
fn code(error: c_int) -> Result<(), c_int> {
    if error == 0 {
        Ok(())
    } else {
        Err(if error > 0 { error } else { libc::EIO })
    }
}
/// Runs `step` over the channel `native` names, through `io`, and the queue
/// pair of an endpoint's view, whose slab's first two frames the proof uses
/// whatever its slots: the route probe's side of the exchange and the
/// proof, with no admission check, and a share server's, whose `admission`
/// is checked while each completion is awaited. Every post loads the
/// endpoint's `fence`, which the link watcher sets once the endpoint's
/// device loses its peer.
///
/// # Safety
/// `view` is a live endpoint view whose resources belong exclusively to the
/// caller and outlive outstanding DMA; `native` stays live for `io` through
/// the call.
#[allow(clippy::too_many_arguments)]
pub(crate) unsafe fn over(
    native: *mut c_void,
    io: &Io,
    view: &resources::Resources,
    fence: &Fence,
    local: &[u8; size_of::<protocol::TLRangePeerWire>()],
    hello: &[u8; size_of::<protocol::TLShareHelloWire>()],
    deadline: f64,
    admission: Option<&dyn Fn() -> c_int>,
    step: impl FnOnce(&Route<'_>) -> Result<(), c_int>,
) -> Result<(), c_int> {
    // SAFETY: the view's live memory region, and the caller's fence, which
    // outlives the step.
    let queue = unsafe { queue::Queue::new(view, 0, fence) };
    let verbs = verbs::Context {
        native: ptr::from_ref(&queue).cast_mut().cast(),
        send: view.send.cast(),
        receive: view.receive.cast(),
        slab: view.slab.cast(),
        data: view.data_bytes,
        slab_bytes: view.slab_bytes,
        slot: 0,
        stop: ptr::null(),
        control: ptr::null(),
        fence,
    };
    let context = Context {
        native,
        qp: view.qp,
        verbs: &verbs,
        local: *local,
    };
    step(&Route {
        c: &context,
        io,
        hello,
        deadline,
        admission,
    })
}

#[cfg(test)]
#[path = "server_route_tests.rs"]
mod tests;
