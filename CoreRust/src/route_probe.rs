//! The authenticated RDMA route probe (Core/RotorFSCore.h): which of a
//! share server's RDMA routes this Mac can prove, from the exact local device
//! and GID it starts on. Over a channel pinned to the server's fingerprint it
//! asks for the share's access and its route list, then, for each server GID
//! in turn, reopens the same local device on the same GID (re-enumeration or
//! a cable move must not substitute another local route), asks again with
//! RDMA required, and runs the nonce-bound route proof as the server's
//! client (server_route::over). The first route proven is the result. The
//! server lists only the GID of its port on the cable the list query came
//! over (inventory::carries), the one GID this device can prove, so a probe
//! makes one attempt and never holds a queue pair toward another cable; a
//! list over a bridge holds every active port, which are tried in order. An
//! empty list fails the probe right after the list query, with no attempt.
//! The probe takes at most 20 s, and each attempt at most 2 s.
//!
//! A probe that fails with ENOMEM says one thing: this Mac's device refused
//! one of the probe's own queue pairs with ENOMEM, because the port's are
//! all taken (`endpoint::creation_error`). The host connects the folder
//! over a slower route then, and says why. Any other step that reports
//! ENOMEM fails the probe with ENOBUFS.
use crate::{
    big_endian::{put_u32, u32_at},
    channel::{ChannelIo, ChannelTable},
    endpoint,
    helper::{self, Endpoint, Failed},
    protocol, queue, server_route,
};
use std::{
    ffi::{CStr, c_char, c_int, c_void},
    sync::atomic::{AtomicI32, Ordering::SeqCst},
};

const FRAME: u32 = protocol::TLShareFrameBytes as u32;
/// A probe endpoint's slots: the route proof receives into its first frame
/// and sends from its second (server_route::Route::prove).
const DEPTH: u32 = 2;
const _: () = assert!(DEPTH as usize * FRAME as usize >= 2 * protocol::TLShareFrameBytes as usize);
const HELLO: usize = size_of::<protocol::TLShareHelloWire>();
const CONFIG: usize = size_of::<protocol::TLShareConfigWire>();
const ROUTE_LIST: usize = size_of::<protocol::TLShareRDMARouteListWire>();
const ROUTES: usize = protocol::TLShareMaximumRDMARoutes as usize;
/// The whole probe's budget and one connection's, in seconds.
const PROBE_SECONDS: f64 = 20.;
const ATTEMPT_SECONDS: f64 = 2.;

/// The channel connect: (context, address, port, fingerprint, timeout in
/// milliseconds, error) to a retained channel, or null with the error set.
/// A link hello's channel is opened by the same call (link_client.rs).
pub(crate) type Connect = unsafe extern "C" fn(
    *mut c_void,
    *const c_char,
    u16,
    *const c_char,
    c_int,
    *mut c_int,
) -> *mut c_void;

/// RotorFSRouteProbeConfig: one route probe as its host configures it.
#[repr(C)]
pub struct Config {
    pub address: *const c_char,
    pub port: u16,
    pub device: *const c_char,
    pub peer_fingerprint: *const c_char,
    pub trust: [u8; 16],
    pub share: [u8; 16],
    pub events: c_int,
    pub channel_io: *const ChannelTable,
    pub context: *mut c_void,
    pub connect: Option<Connect>,
    pub stop: *const AtomicI32,
}

core_layout! {
    RotorFSRouteProbeConfig(Config): size 104, align 8 {
        address: 0,
        port: 8,
        device: 16,
        peerFingerprint = peer_fingerprint: 24,
        trust: 32,
        share: 48,
        events: 64,
        channelIO = channel_io: 72,
        context: 80,
        connect: 88,
        stop: 96,
    }
}

/// A device name the probe reopens: 1 to 63 letters, digits and underscores.
fn device_valid(name: &[u8]) -> bool {
    !name.is_empty()
        && name.len() < protocol::TLShareRDMADeviceBytes as usize
        && name.iter().all(|&b| b.is_ascii_alphanumeric() || b == b'_')
}
/// The hello this probe sends: the share and trust, `flags`, and the client
/// and server GIDs, zero until the routes are tried.
fn hello(config: &Config, flags: u64) -> [u8; HELLO] {
    let mut hello = [0; HELLO];
    put_u32(&mut hello, 0, protocol::TLShareHelloMagic as u32);
    put_u32(&mut hello, 4, protocol::TLShareProtocolVersion as u32);
    put_u32(&mut hello, 8, flags as u32);
    hello[16..32].copy_from_slice(&config.share);
    hello[32..48].copy_from_slice(&config.trust);
    hello
}
/// The server's answer to an access query: this build's version and fixed
/// geometry, no status, transport, link, channel or session, no access
/// beyond read-write, a name, and the share and trust the hello named.
fn config_valid(config: &[u8; CONFIG], hello: &[u8; HELLO]) -> bool {
    let name = u32_at(config, 32);
    u32_at(config, 0) as u64 == protocol::TLShareConfigMagic as u64
        && u32_at(config, 4) as u64 == protocol::TLShareProtocolVersion as u64
        && u32_at(config, 8) == 0
        && u32_at(config, 116) == 0
        && u32_at(config, 120) == 0
        && config[36..52].iter().all(|&b| b == 0)
        && u32_at(config, 12) as u64 & !(protocol::TLShareFlagReadWrite as u64) == 0
        && u32_at(config, 16) as u64 == protocol::TLShareSlotBytes as u64
        && u32_at(config, 20) as u64 == protocol::TLShareDepth as u64
        && u32_at(config, 24) as u64 == protocol::TLShareMaximumRetries as u64
        && u32_at(config, 28) as u64 == protocol::TLShareAckEveryBatches as u64
        && name > 0
        && name as u64 <= protocol::SHARE_NAME_BYTES as u64
        && config[124..140] == hello[16..32]
        && config[140..156] == hello[32..48]
        && config[156..204].iter().all(|&b| b == 0)
}
/// A route list this build speaks: valid GIDs in strictly ascending order,
/// at most TLShareMaximumRDMARoutes, and zero past the count.
fn route_list_valid(list: &[u8; ROUTE_LIST]) -> bool {
    let count = u32_at(list, 8) as usize;
    if u32_at(list, 0) as u64 != protocol::TLShareRDMARouteListMagic as u64
        || u32_at(list, 4) as u64 != protocol::TLShareProtocolVersion as u64
        || u32_at(list, 12) != 0
        || count > ROUTES
    {
        return false;
    }
    let gid = |index: usize| &list[16 + 16 * index..32 + 16 * index];
    (0..ROUTES).all(|index| {
        if index >= count {
            gid(index).iter().all(|&b| b == 0)
        } else {
            protocol::gid_valid(gid(index)) && (index == 0 || gid(index - 1) < gid(index))
        }
    })
}
/// The probe's result: the access the server granted, the route proven,
/// the device, and the identities the probe was pinned to, the fingerprint
/// in lowercase.
fn result_line(
    granted: u32,
    client: &[u8; 16],
    server: &[u8],
    device: &str,
    fingerprint: &[u8],
    trust: &[u8; 16],
    share: &[u8; 16],
) -> String {
    format!(
        "{{\"access\":\"{}\",\"clientGID\":\"{}\",\"serverGID\":\"{}\",\"device\":\"{device}\",\
         \"peerFingerprint\":\"{}\",\"trustID\":\"{}\",\"shareID\":\"{}\"}}\n",
        if granted as u64 & protocol::TLShareFlagReadWrite as u64 != 0 {
            "read_write"
        } else {
            "read_only"
        },
        helper::hex(client),
        helper::hex(server),
        String::from_utf8_lossy(&fingerprint.to_ascii_lowercase()),
        helper::uuid(trust),
        helper::uuid(share),
    )
}

/// One pinned channel, cancelled and released when dropped. The end that
/// makes a link runs its link hello over one too (link_client.rs).
pub(crate) struct Link<'a> {
    pub(crate) io: &'a ChannelIo,
    pub(crate) channel: *mut c_void,
    pub(crate) stop: &'a AtomicI32,
}
impl Drop for Link<'_> {
    fn drop(&mut self) {
        // SAFETY: the retain connect handed this link, released once.
        unsafe {
            (self.io.cancel)(self.channel);
            (self.io.release)(self.channel);
        }
    }
}
impl Link<'_> {
    /// Sends `hello` and reads the server's answer: Ok, or the transfer's
    /// errno, or the answer's nonzero status, EPROTO for an answer that is
    /// not valid otherwise.
    fn hello(&self, hello: &[u8; HELLO], deadline: f64) -> Result<[u8; CONFIG], c_int> {
        let mut config = [0; CONFIG];
        self.write(hello, deadline)?;
        self.read(&mut config, deadline)?;
        if !config_valid(&config, hello) {
            let status = u32_at(&config, 8);
            return Err(if status != 0 {
                status as c_int
            } else {
                libc::EPROTO
            });
        }
        Ok(config)
    }
    pub(crate) fn read(&self, bytes: &mut [u8], deadline: f64) -> Result<(), c_int> {
        match self.io.read_full(
            self.channel,
            bytes.as_mut_ptr(),
            bytes.len(),
            deadline,
            self.stop,
        ) {
            0 => Ok(()),
            error => Err(error),
        }
    }
    pub(crate) fn write(&self, bytes: &[u8], deadline: f64) -> Result<(), c_int> {
        match self
            .io
            .write_full(self.channel, bytes.as_ptr(), bytes.len(), deadline)
        {
            0 => Ok(()),
            error => Err(error),
        }
    }
}
/// The route proof's transfers over a link (server_route::Io).
unsafe extern "C" fn link_read(
    native: *mut c_void,
    bytes: *mut u8,
    length: usize,
    deadline: f64,
) -> c_int {
    // SAFETY: the attempt's live link, borrowed through the proof.
    let link = unsafe { &*native.cast::<Link>() };
    link.io
        .read_full(link.channel, bytes, length, deadline, link.stop)
}
unsafe extern "C" fn link_write(
    native: *mut c_void,
    bytes: *const u8,
    length: usize,
    deadline: f64,
) -> c_int {
    // SAFETY: as above.
    let link = unsafe { &*native.cast::<Link>() };
    link.io.write_full(link.channel, bytes, length, deadline)
}
unsafe extern "C" fn link_check(native: *mut c_void) -> c_int {
    // SAFETY: as above.
    let link = unsafe { &*native.cast::<Link>() };
    link.io.check(link.channel, link.stop)
}
pub(crate) static LINK: server_route::Io = server_route::Io {
    read: link_read,
    write: link_write,
    check: link_check,
};

/// A configuration a run accepts, with its channel table resolved.
struct Probe<'a> {
    config: &'a Config,
    device: &'a CStr,
    fingerprint: &'a CStr,
    io: ChannelIo,
    connect: Connect,
    stop: &'a AtomicI32,
}
impl<'a> Probe<'a> {
    /// The configuration's parts, or None when it is incomplete: an address
    /// and nonzero port, a device name it can reopen, a fingerprint of 64
    /// hexadecimal digits, nonzero trust and share, an event descriptor, a
    /// complete channel table and a connect, as the option parser requires
    /// them.
    ///
    /// # Safety
    /// The strings are null or terminated, and the channel table null or
    /// readable, all for as long as the run lasts.
    unsafe fn new(config: &'a Config) -> Option<Self> {
        if config.address.is_null()
            || config.device.is_null()
            || config.peer_fingerprint.is_null()
            || config.port == 0
            || config.events < 0
            || config.trust == [0; 16]
            || config.share == [0; 16]
        {
            return None;
        }
        // SAFETY: the caller's terminated strings.
        let (device, fingerprint) = unsafe {
            (
                CStr::from_ptr(config.device),
                CStr::from_ptr(config.peer_fingerprint),
            )
        };
        let digits = fingerprint.to_bytes();
        if !device_valid(device.to_bytes())
            || digits.len() != 64
            || !digits.iter().all(u8::is_ascii_hexdigit)
        {
            return None;
        }
        Some(Self {
            config,
            device,
            fingerprint,
            // SAFETY: the caller's readable table, or null.
            io: unsafe { config.channel_io.as_ref() }.and_then(ChannelIo::complete)?,
            connect: config.connect?,
            stop: helper::stop_flag(config.stop),
        })
    }
    fn stopped(&self) -> bool {
        self.stop.load(SeqCst) != 0
    }
    /// A channel to the server pinned to its fingerprint, opened before
    /// `deadline`, whose TLS peer has exactly that fingerprint: the link, or
    /// ETIMEDOUT, the connect's errno, or EACCES for another fingerprint.
    fn connect(&self, deadline: f64) -> Result<Link<'_>, c_int> {
        let remaining = deadline - queue::monotonic();
        if remaining <= 0. {
            return Err(libc::ETIMEDOUT);
        }
        let mut error = 0;
        // SAFETY: the host's callback and context, the configuration's
        // terminated strings, and an exclusive error output.
        let channel = unsafe {
            (self.connect)(
                self.config.context,
                self.config.address,
                self.config.port,
                self.fingerprint.as_ptr(),
                (remaining * 1000.) as c_int,
                &mut error,
            )
        };
        if channel.is_null() {
            return Err(if error == 0 { libc::EIO } else { error });
        }
        let link = Link {
            io: &self.io,
            channel,
            stop: self.stop,
        };
        let mut text = [0 as c_char; 65];
        // SAFETY: the link's channel and a 65-byte output.
        let copied = unsafe { (self.io.peer_fingerprint)(channel, text.as_mut_ptr()) };
        text[64] = 0;
        // SAFETY: a terminated buffer.
        let presented = unsafe { CStr::from_ptr(text.as_ptr()) };
        if copied != 0
            || !presented
                .to_bytes()
                .eq_ignore_ascii_case(self.fingerprint.to_bytes())
        {
            return Err(libc::EACCES);
        }
        Ok(link)
    }
    /// Proves the first route it can before `total` and writes it. `open`
    /// opens each endpoint as Endpoint::open does: (device, GID, message
    /// bytes, depth).
    fn run(
        &self,
        total: f64,
        mut open: impl FnMut(&CStr, Option<&[u8; 16]>, u32, u32) -> Result<Endpoint, c_int>,
    ) -> Result<(), Failed> {
        let client: [u8; 16] = {
            let initial = open(self.device, None, FRAME, DEPTH)
                .map_err(|error| Failed::new(error, "the local RDMA device could not be opened"))?;
            initial.peer[20..36].try_into().unwrap()
        };
        // A port the user turned off for folders proves no route from this
        // end either, and no queue pair is made on it to try.
        if crate::inventory::off(self.device.to_bytes()) {
            return Err(Failed::new(
                libc::ENODEV,
                "the Thunderbolt port is turned off for RotorFS",
            ));
        }
        let (granted, routes) = self.routes(total)?;
        let mut hello = hello(
            self.config,
            (protocol::TLShareFlagAccessQuery | protocol::TLShareFlagRequireRDMA) as u64,
        );
        hello[96..112].copy_from_slice(&client);
        for index in 0..u32_at(&routes, 8) as usize {
            if self.stopped() || queue::monotonic() >= total {
                break;
            }
            hello[112..128].copy_from_slice(&routes[16 + 16 * index..32 + 16 * index]);
            let deadline = total.min(queue::monotonic() + ATTEMPT_SECONDS);
            let endpoint = open(self.device, Some(&client), FRAME, DEPTH).map_err(|error| {
                Failed::new(error, "the local RDMA route could not be reopened")
            })?;
            if self.attempt(&endpoint, &hello, granted, deadline).is_err() {
                continue;
            }
            drop(endpoint);
            let line = result_line(
                granted,
                &client,
                &hello[112..128],
                &self.device.to_string_lossy(),
                self.fingerprint.to_bytes(),
                &self.config.trust,
                &self.config.share,
            );
            return helper::emit(self.config.events, line.as_bytes())
                .map_err(|error| Failed::bare(endpoint::elsewhere(error)));
        }
        Err(if self.stopped() {
            Failed::new(libc::EINTR, "the route probe was stopped")
        } else {
            Failed::new(libc::ENODEV, "no advertised RDMA route was proven")
        })
    }
    /// The access the server grants, as its answer carries it, and its
    /// valid route list, asked for over one channel within 2 s.
    fn routes(&self, total: f64) -> Result<(u32, [u8; ROUTE_LIST]), Failed> {
        let deadline = total.min(queue::monotonic() + ATTEMPT_SECONDS);
        // Neither the connection nor the server's answer asked this Mac's
        // port for a queue pair: their ENOMEM is not the port's refusal.
        let link = self.connect(deadline).map_err(|error| {
            Failed::new(
                endpoint::elsewhere(error),
                "the authenticated route list connection failed",
            )
        })?;
        let hello = hello(
            self.config,
            (protocol::TLShareFlagAccessQuery | protocol::TLShareFlagRouteList) as u64,
        );
        let mut routes = [0; ROUTE_LIST];
        let answer = link
            .hello(&hello, deadline)
            .and_then(|config| link.read(&mut routes, deadline).map(|()| config));
        drop(link);
        match answer {
            Ok(config) if route_list_valid(&routes) => Ok((u32_at(&config, 12), routes)),
            Ok(_) => Err(Failed::new(
                libc::EPROTO,
                "the server returned no valid RDMA route list",
            )),
            Err(error) => Err(Failed::new(
                endpoint::elsewhere(error),
                "the server returned no valid RDMA route list",
            )),
        }
    }
    /// One route: a channel, the access query with RDMA required, which must
    /// grant what the first did, then the endpoint exchange and the route
    /// proof as the server's client over `endpoint`.
    fn attempt(
        &self,
        endpoint: &Endpoint,
        hello: &[u8; HELLO],
        granted: u32,
        deadline: f64,
    ) -> Result<(), c_int> {
        let link = self.connect(deadline)?;
        if u32_at(&link.hello(hello, deadline)?, 12) != granted {
            return Err(libc::EACCES);
        }
        let mut proof = [0; 80];
        // SAFETY: the attempt's own endpoint, whose resources outlive the
        // proof's DMA, and its live link.
        let proven = unsafe {
            server_route::over(
                (&raw const link).cast_mut().cast(),
                &LINK,
                &endpoint.view,
                &endpoint.fence,
                &endpoint.peer,
                hello,
                deadline,
                None,
                |route| {
                    route.exchange(false).map_err(|_| libc::EPROTO)?;
                    route.prove(false, &mut proof)
                },
            )
        };
        helper::zero(&mut proof);
        proven
    }
}

/// Runs one route probe: 0, or the errno with the failure text in `failure`.
///
/// # Safety
/// `config` is null or a readable configuration whose pointers are null or
/// live until the call returns; `failure` is null or writable for
/// `failure_bytes` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSRouteProbeRun(
    config: *const Config,
    failure: *mut c_char,
    failure_bytes: usize,
) -> c_int {
    // SAFETY: the caller's configuration, or null, and its strings and table.
    let probe = unsafe { config.as_ref() }.and_then(|config| unsafe { Probe::new(config) });
    let result = match probe {
        Some(probe) => probe.run(queue::monotonic() + PROBE_SECONDS, Endpoint::open),
        None => Err(Failed::new(
            libc::EINVAL,
            "invalid route probe configuration",
        )),
    };
    // SAFETY: the caller's failure buffer.
    unsafe { helper::report(result, failure, failure_bytes) }
}

#[cfg(test)]
#[path = "route_probe_tests.rs"]
mod tests;
