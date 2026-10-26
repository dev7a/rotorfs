//! The physical peer proof (Core/RotorFSCore.h), in either role, over
//! an authenticated channel its host opened. The two Macs swap queue-pair
//! endpoints over the channel and connect their queue pairs, then send one
//! 4096-byte frame each way over RDMA: the client first, the server once it
//! has checked the client's. A frame carries the sender's certificate, the
//! challenge, the transaction ID and the trust ID. The other Mac's frame must
//! be this build's version and the other role, name the same transaction,
//! trust ID and challenge (so a frame replayed from another proof fails),
//! and carry exactly the certificate the channel's TLS peer presented, whose
//! fingerprint the receipt names. Every channel wait checks the stop flag or
//! ends within the control phase's 10 s, every completion wait checks it
//! before each poll and ends after 10 s, and the frames, the slab and the
//! peer's certificate are zeroed after use.
use crate::{
    big_endian::{put_u32, u16_at, u32_at},
    channel::{ChannelIo, ChannelTable},
    endpoint,
    helper::{self, Endpoint, Failed, PEER_BYTES},
    protocol, queue,
};
use std::{
    ffi::{CStr, c_char, c_int, c_void},
    ptr, slice,
    sync::atomic::{AtomicI32, Ordering::SeqCst},
};

const FRAME: usize = protocol::TLPeerProofFrameBytes as usize;
/// A proof endpoint's one slot: the client receives into it again once its
/// SEND completed.
const DEPTH: u32 = 1;
const WIRE: usize = size_of::<protocol::TLPeerProofWire>();
/// The TLS layer (Security/RotorFSTLS.swift) accepts no peer leaf larger
/// than this same constant, so a frame can carry any certificate the
/// channel's TLS peer presented.
const CERTIFICATE: usize = protocol::TLPeerProofCertificateBytes as usize;
/// The certificate follows the wire's fixed fields.
const CERTIFICATE_AT: usize = WIRE - CERTIFICATE;
const CLIENT: u32 = protocol::TLPeerProofRoleClient;
const SERVER: u32 = protocol::TLPeerProofRoleServer;
const _: () = assert!(WIRE <= FRAME && CERTIFICATE <= u16::MAX as usize);

/// The local certificate copy: (context, certificate, bytes in and out,
/// message, message bytes) to 0 or an errno.
type LocalCertificate =
    unsafe extern "C" fn(*mut c_void, *mut u8, *mut usize, *mut c_char, usize) -> c_int;

/// RotorFSPeerProofConfig: one physical peer proof as its host configures it.
#[repr(C)]
pub struct Config {
    pub device: *const c_char,
    pub transaction: [u8; 16],
    pub trust: [u8; 16],
    pub challenge: [u8; 32],
    pub server: bool,
    pub events: c_int,
    pub channel_io: *const ChannelTable,
    pub channel: *mut c_void,
    pub stop: *const AtomicI32,
    pub context: *mut c_void,
    pub local_certificate: Option<LocalCertificate>,
}

core_layout! {
    RotorFSPeerProofConfig(Config): size 120, align 8 {
        device: 0,
        transaction: 8,
        trust: 24,
        challenge: 40,
        server: 72,
        events: 76,
        channelIO = channel_io: 80,
        channel: 88,
        stop: 96,
        context: 104,
        localCertificate = local_certificate: 112,
    }
}

/// The peer_proof_ready record for the bound `port`.
fn ready_line(config: &Config, port: u16) -> String {
    format!(
        "{{\"event\":\"peer_proof_ready\",\"port\":{port},\"transactionID\":\"{}\",\
         \"trustID\":\"{}\",\"challenge\":\"{}\"}}\n",
        helper::uuid(&config.transaction),
        helper::uuid(&config.trust),
        helper::hex(&config.challenge),
    )
}
/// The receipt: the peer's fingerprint, the proof's identifiers, and a
/// receipt ID of its own.
fn receipt_line(config: &Config, fingerprint: &[u8; 64], receipt: &[u8; 16]) -> String {
    format!(
        "{{\"peerFingerprint\":\"{}\",\"transactionID\":\"{}\",\"trustID\":\"{}\",\
         \"challenge\":\"{}\",\"receiptID\":\"{}\"}}\n",
        String::from_utf8_lossy(fingerprint),
        helper::uuid(&config.transaction),
        helper::uuid(&config.trust),
        helper::hex(&config.challenge),
        helper::uuid(receipt),
    )
}
/// A random version 4 UUID that is neither zero nor either of the proof's
/// identifiers (uuid_generate_random).
fn receipt_id(config: &Config) -> [u8; 16] {
    let mut id = [0; 16];
    loop {
        // SAFETY: the system's random bytes fill the exclusive identifier.
        unsafe { libc::arc4random_buf(id.as_mut_ptr().cast(), id.len()) };
        id[6] = (id[6] & 0x0f) | 0x40;
        id[8] = (id[8] & 0x3f) | 0x80;
        if !helper::equal(&id, &config.transaction) && !helper::equal(&id, &config.trust) {
            return id;
        }
    }
}

/// The frame's own checks against the proof's identifiers: EPROTO for a
/// frame that is not this build's version or whose certificate length or
/// padding is out of bounds, EACCES for another role, transaction, trust ID
/// or challenge.
fn validate_wire(config: &Config, wire: &[u8; WIRE], role: u32) -> Result<(), c_int> {
    let certificate = u16_at(wire, 80) as usize;
    if u32_at(wire, 0) as u64 != protocol::TLPeerProofMagic as u64
        || u32_at(wire, 4) as u64 != protocol::TLPeerProofVersion as u64
        || u32_at(wire, 12) != 0
        || u16_at(wire, 82) != 0
        || certificate == 0
        || certificate > CERTIFICATE
        || wire[CERTIFICATE_AT + certificate..].iter().any(|&b| b != 0)
    {
        return Err(libc::EPROTO);
    }
    if u32_at(wire, 8) != role
        || !helper::equal(&wire[16..32], &config.transaction)
        || !helper::equal(&wire[32..48], &config.trust)
        || !helper::equal(&wire[48..80], &config.challenge)
    {
        return Err(libc::EACCES);
    }
    Ok(())
}
/// Whether the frame carries exactly `certificate`.
fn certificate_matches(wire: &[u8; WIRE], certificate: &[u8]) -> bool {
    let length = u16_at(wire, 80) as usize;
    length > 0
        && length <= CERTIFICATE
        && length == certificate.len()
        && helper::equal(&wire[CERTIFICATE_AT..CERTIFICATE_AT + length], certificate)
}
fn fingerprint_valid(fingerprint: &[u8]) -> bool {
    fingerprint.len() == 64 && fingerprint.iter().all(u8::is_ascii_hexdigit)
}

/// Writes `wire` into the endpoint's one slot, zero-padded to the frame, and
/// sends it as message `sequence`: Ok once its SEND completed, or the errno
/// a refused post or a failed wait left (EINTR once stopped), EIO for none.
///
/// # Safety
/// `queue` is the live endpoint's, whose one slot nothing else uses.
unsafe fn send(
    queue: &queue::Queue,
    stop: queue::Stop,
    wire: &[u8; WIRE],
    sequence: u64,
) -> Result<(), c_int> {
    // SAFETY: the slot's FRAME bytes, idle until the SEND is posted.
    unsafe {
        ptr::write_bytes(queue.slab, 0, FRAME);
        ptr::copy_nonoverlapping(wire.as_ptr(), queue.slab, WIRE);
    }
    helper::clear_errno();
    let live = || if stop.requested() { libc::EINTR } else { 0 };
    // SAFETY: the caller's endpoint and its prepared slot, which stays
    // untouched until the completion this thread alone waits for.
    unsafe {
        queue
            .post_sends(sequence, 1, 0, None)
            .and_then(|()| queue.poll_completions(sequence, 1, false, stop, live))
    }
    .map_err(|()| queue::errno_or(libc::EIO))
}
/// Waits for the receive of message `sequence` into the endpoint's one slot
/// and copies the frame out: Ok, EPROTO for padding that is not zero, or the
/// errno the wait left (EINTR once stopped), EIO for none.
///
/// # Safety
/// As for send(), with the receive posted.
unsafe fn receive(
    queue: &queue::Queue,
    stop: queue::Stop,
    wire: &mut [u8; WIRE],
    sequence: u64,
) -> Result<(), c_int> {
    helper::clear_errno();
    let live = || if stop.requested() { libc::EINTR } else { 0 };
    // SAFETY: the caller's endpoint, whose completions this thread alone
    // consumes.
    unsafe { queue.poll_completions(sequence, 1, true, stop, live) }
        .map_err(|()| queue::errno_or(libc::EIO))?;
    // SAFETY: the receive of a full frame completed, so the slot is whole
    // and no device writes it.
    let frame = unsafe { slice::from_raw_parts(queue.slab, FRAME) };
    if frame[WIRE..].iter().any(|&b| b != 0) {
        return Err(libc::EPROTO);
    }
    wire.copy_from_slice(&frame[..WIRE]);
    Ok(())
}

/// A configuration a run accepts, with its channel table resolved.
struct Proof<'a> {
    config: &'a Config,
    device: &'a CStr,
    io: ChannelIo,
    stop: &'a AtomicI32,
    local_certificate: LocalCertificate,
}
impl<'a> Proof<'a> {
    /// The configuration's parts, or None when it is incomplete: a device,
    /// an event descriptor, a complete channel table, the certificate copy,
    /// and nonzero, distinct transaction and trust IDs, as the option parser
    /// requires them.
    ///
    /// # Safety
    /// The device is null or terminated, and the channel table null or
    /// readable, both for as long as the run lasts.
    unsafe fn new(config: &'a Config) -> Option<Self> {
        let zero = [0; 16];
        if config.device.is_null()
            || config.events < 0
            || helper::equal(&config.transaction, &zero)
            || helper::equal(&config.trust, &zero)
            || helper::equal(&config.transaction, &config.trust)
        {
            return None;
        }
        Some(Self {
            config,
            // SAFETY: the caller's terminated device name.
            device: unsafe { CStr::from_ptr(config.device) },
            // SAFETY: the caller's readable table, or null.
            io: unsafe { config.channel_io.as_ref() }.and_then(ChannelIo::complete)?,
            stop: helper::stop_flag(config.stop),
            local_certificate: config.local_certificate?,
        })
    }
    fn stopped(&self) -> bool {
        self.stop.load(SeqCst) != 0
    }
    /// Opens the endpoint on the device through `open`, as Endpoint::open
    /// does (device, GID, message bytes, depth), proves the peer and writes
    /// the receipt.
    fn run(
        &self,
        open: impl FnOnce(&CStr, Option<&[u8; 16]>, u32, u32) -> Result<Endpoint, c_int>,
    ) -> Result<(), Failed> {
        if self.config.channel.is_null() {
            return Err(Failed::new(
                libc::EACCES,
                "the peer proof has no authenticated channel",
            ));
        }
        let endpoint = open(self.device, None, FRAME as u32, DEPTH)
            .map_err(|error| Failed::new(error, "the local RDMA device could not be opened"))?;
        let fingerprint = self.prove(endpoint)?;
        let mut id = receipt_id(self.config);
        let mut line = receipt_line(self.config, &fingerprint, &id).into_bytes();
        let written = helper::emit(self.config.events, &line);
        helper::zero(&mut id);
        helper::zero(&mut line);
        written.map_err(Failed::bare)
    }
    /// Proves the peer over `endpoint`, which it releases: the peer's
    /// fingerprint, or the failure with its text.
    fn prove(&self, endpoint: Endpoint) -> Result<[u8; 64], Failed> {
        let queue = endpoint.queue(FRAME as u32);
        let stop = queue::Stop {
            own: self.config.stop,
            process: ptr::null(),
        };
        if self.config.server {
            helper::clear_errno();
            // SAFETY: the new endpoint's idle slot.
            if unsafe { queue.post_receives(1, 1) }.is_err() {
                let error = queue::errno_or(libc::EIO);
                drop(endpoint);
                return Err(Failed::new(
                    error,
                    "the peer proof receive could not be posted",
                ));
            }
        }
        // The four steps of the endpoint exchange fail one at a time and say
        // which, with their errno. A peer that closed answers the read at
        // once with ECONNRESET, which is the other Mac's own failure
        // speaking; a queue pair the device refuses to connect is this Mac's
        // refusal of the remote endpoint.
        if let Err((error, step)) = self.exchange(&endpoint) {
            drop(endpoint);
            return Err(if self.stopped() {
                Failed::new(error, "the peer proof was stopped")
            } else if error != 0 {
                Failed::new(error, format!("{step}: {}", helper::strerror(error)))
            } else {
                Failed::new(error, step)
            });
        }
        let mut local = [0; WIRE];
        let mut remote = [0; WIRE];
        let result = self.frames(&queue, stop, &mut local, &mut remote);
        helper::zero(&mut local);
        helper::zero(&mut remote);
        // SAFETY: the endpoint's slab, which no Rust reference borrows.
        unsafe { helper::zero_raw(endpoint.view.slab.cast(), endpoint.view.slab_bytes) };
        drop(endpoint);
        result.map_err(|failed| match failed.text {
            Some(_) => failed,
            None if self.stopped() => Failed::new(failed.error, "the peer proof was stopped"),
            None => Failed::new(failed.error, "the physical proof exchange failed"),
        })
    }
    /// Swaps endpoints with the peer over the channel and connects the
    /// queue pair to the peer's: Ok, or the errno and the step that failed.
    fn exchange(&self, endpoint: &Endpoint) -> Result<(), (c_int, &'static str)> {
        let channel = self.config.channel;
        let deadline = queue::monotonic() + crate::server::TLControlPhaseTimeoutSeconds as f64;
        let mut local = endpoint.peer;
        put_u32(&mut local, 0, protocol::TLSharePeerMagic as u32);
        put_u32(&mut local, 4, protocol::TLShareProtocolVersion as u32);
        let error = self
            .io
            .write_full(channel, local.as_ptr(), PEER_BYTES, deadline);
        if error != 0 {
            return Err((error, "the peer endpoint could not be sent"));
        }
        let mut remote = [0; PEER_BYTES];
        let error = self.io.read_full(
            channel,
            remote.as_mut_ptr(),
            PEER_BYTES,
            deadline,
            self.stop,
        );
        if error != 0 {
            return Err((error, "the peer endpoint was not received"));
        }
        if u32_at(&remote, 0) as u64 != protocol::TLSharePeerMagic as u64
            || u32_at(&remote, 4) as u64 != protocol::TLShareProtocolVersion as u64
        {
            return Err((
                libc::EPROTO,
                "the peer endpoint was not a peer wire this build speaks",
            ));
        }
        put_u32(&mut remote, 0, protocol::TLRangePeerMagic as u32);
        put_u32(&mut remote, 4, protocol::TLRangeProtocolVersion as u32);
        // SAFETY: the endpoint's queue pair, in INIT with only the proof's
        // receive posted, which this run alone uses.
        unsafe { endpoint::connect(endpoint.view.qp, &endpoint.peer, &remote) }.map_err(|refusal| {
            helper::diagnose(&refusal.message().to_string_lossy());
            (
                refusal.error(),
                "the queue pair could not connect to the peer endpoint",
            )
        })
    }
    /// The frames over the connected queue pair: the client sends first and
    /// then receives; the server receives, checks, and then sends. The
    /// peer's fingerprint, or the failure, with its text for a frame or an
    /// identity that does not check out.
    fn frames(
        &self,
        queue: &queue::Queue,
        stop: queue::Stop,
        local: &mut [u8; WIRE],
        remote: &mut [u8; WIRE],
    ) -> Result<[u8; 64], Failed> {
        let server = self.config.server;
        self.local_wire(if server { SERVER } else { CLIENT }, local)
            .map_err(Failed::bare)?;
        let role = if server { CLIENT } else { SERVER };
        if server {
            // SAFETY: the run's endpoint, whose receive is posted.
            unsafe { receive(queue, stop, remote, 1) }.map_err(Failed::bare)?;
            let fingerprint = self.validate_remote(remote, role)?;
            // SAFETY: the run's endpoint, whose slot the receive left idle.
            unsafe { send(queue, stop, local, 2) }.map_err(Failed::bare)?;
            return Ok(fingerprint);
        }
        // SAFETY: the run's endpoint and its idle slot.
        unsafe { send(queue, stop, local, 1) }.map_err(Failed::bare)?;
        helper::clear_errno();
        // SAFETY: the slot is idle again once the SEND completed.
        unsafe {
            ptr::write_bytes(queue.slab, 0, FRAME);
            queue.post_receives(2, 1)
        }
        .map_err(|()| Failed::bare(queue::errno_or(libc::EIO)))?;
        // SAFETY: the run's endpoint, whose receive is posted.
        unsafe { receive(queue, stop, remote, 2) }.map_err(Failed::bare)?;
        self.validate_remote(remote, role)
    }
    /// This Mac's frame in `role`, with the certificate it presents over
    /// TLS; the copy's diagnostic goes to standard error.
    fn local_wire(&self, role: u32, wire: &mut [u8; WIRE]) -> Result<(), c_int> {
        wire.fill(0);
        put_u32(wire, 0, protocol::TLPeerProofMagic as u32);
        put_u32(wire, 4, protocol::TLPeerProofVersion as u32);
        put_u32(wire, 8, role);
        wire[16..32].copy_from_slice(&self.config.transaction);
        wire[32..48].copy_from_slice(&self.config.trust);
        wire[48..80].copy_from_slice(&self.config.challenge);
        let mut length = CERTIFICATE;
        let mut message = [0 as c_char; 256];
        // SAFETY: the host's callback and context, the frame's certificate
        // field of `length` bytes and a message buffer, all lent for the call.
        let error = unsafe {
            (self.local_certificate)(
                self.config.context,
                wire[CERTIFICATE_AT..].as_mut_ptr(),
                &mut length,
                message.as_mut_ptr(),
                message.len(),
            )
        };
        if error != 0 || length == 0 || length > CERTIFICATE {
            message[message.len() - 1] = 0;
            // SAFETY: a terminated buffer.
            let message = unsafe { CStr::from_ptr(message.as_ptr()) };
            if !message.is_empty() {
                helper::diagnose(&message.to_string_lossy());
            }
            helper::zero(wire);
            return Err(if error != 0 { error } else { libc::EIO });
        }
        wire[80..82].copy_from_slice(&(length as u16).to_be_bytes());
        Ok(())
    }
    /// Checks the peer's frame in `role` and that it carries exactly the
    /// certificate the channel's TLS peer presented: the peer's fingerprint,
    /// or the failure the proof coordinator reads.
    fn validate_remote(&self, wire: &[u8; WIRE], role: u32) -> Result<[u8; 64], Failed> {
        validate_wire(self.config, wire, role)
            .map_err(|error| Failed::new(error, "rotorfs_peer_proof_error=invalid_proof"))?;
        let channel = self.config.channel;
        let mut certificate = [0; CERTIFICATE];
        let mut length = CERTIFICATE;
        // SAFETY: the host's channel and an exclusive buffer of `length`
        // bytes, lent for the call.
        let copied =
            unsafe { (self.io.peer_certificate)(channel, certificate.as_mut_ptr(), &mut length) };
        let mut text = [0 as c_char; 65];
        let matched = copied == 0
            && length <= CERTIFICATE
            && certificate_matches(wire, &certificate[..length])
            // SAFETY: the host's channel and a 65-byte output.
            && unsafe { (self.io.peer_fingerprint)(channel, text.as_mut_ptr()) } == 0;
        helper::zero(&mut certificate);
        let fingerprint: [u8; 64] = std::array::from_fn(|index| text[index] as u8);
        if !matched || !fingerprint_valid(&fingerprint) {
            return Err(Failed::new(
                libc::EACCES,
                "rotorfs_peer_proof_error=peer_identity_mismatch",
            ));
        }
        Ok(fingerprint)
    }
}

/// Writes the server's peer_proof_ready record for the bound port.
///
/// # Safety
/// `config` is null or a readable configuration whose pointers are null or
/// live for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSPeerProofReady(config: *const Config, port: u16) -> c_int {
    // SAFETY: the caller's configuration, or null.
    let Some(config) = (unsafe { config.as_ref() }) else {
        return libc::EINVAL;
    };
    // SAFETY: as above.
    if port == 0 || unsafe { Proof::new(config) }.is_none() {
        return libc::EINVAL;
    }
    match helper::emit(config.events, ready_line(config, port).as_bytes()) {
        Ok(()) => 0,
        Err(error) => error,
    }
}
/// Runs one peer proof over the host's channel: 0, or the errno with the
/// failure text in `failure`.
///
/// # Safety
/// `config` is null or a readable configuration whose pointers are null or
/// live until the call returns, and whose channel the host keeps open that
/// long; `failure` is null or writable for `failure_bytes` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSPeerProofRun(
    config: *const Config,
    failure: *mut c_char,
    failure_bytes: usize,
) -> c_int {
    // SAFETY: the caller's configuration, or null.
    let proof = unsafe { config.as_ref() }.and_then(|config| unsafe { Proof::new(config) });
    let result = match proof {
        Some(proof) => proof.run(Endpoint::open),
        None => Err(Failed::new(
            libc::EINVAL,
            "invalid peer proof configuration",
        )),
    };
    // SAFETY: the caller's failure buffer.
    unsafe { helper::report(result, failure, failure_bytes) }
}

#[cfg(test)]
#[path = "peer_proof_tests.rs"]
mod tests;
