//! The link a folder this Mac mounts is a channel of, and the folder's
//! place on it.
//!
//! Two Macs keep one link over each route: one proved queue pair, which
//! the Agent owns, and whose pool is the Agent's own. It carries the
//! folders this Mac mounts from the peer and the sessions of the folders it
//! shares with the peer, and either Mac makes it, whichever needs it first.
//! `ensure` returns it when it is up, also when the peer made it, and makes
//! it when it is not, with a link hello (`TLShareFlagLink`) on a TLS channel
//! of its own to the port of one of the peer's shares:
//!
//! 1. The host opens a channel pinned to the peer's fingerprint, and the
//!    channel's TLS peer must present exactly that fingerprint.
//! 2. The hello goes out: a query that requires RDMA, with Link, the share
//!    and trust the caller names and the two GIDs. The server's config must
//!    name this build's cells, the RDMA transport, a link ID that is not
//!    zero and channel 0.
//! 3. The queue pair is created on the exact device and GID the caller
//!    names, with the geometry of the server's end of a link, only now: a
//!    hello that is refused creates none.
//! 4. The route exchange and the nonce-bound proof run as a route probe's
//!    do (server_route.rs), on the new queue pair. The server adopts its
//!    end before it writes Accepted.
//! 5. The proved queue pair goes to the registry of links under the ID the
//!    server drew. The channel is closed: the link needs no TLS of its own.
//!
//! The link then has no channel, and retires if none is attached within the
//! registry's time for a first channel. One call at a time settles the link
//! to a peer over a route (`links::Registry::ensure`): the others wait for
//! it and take what it made.
//!
//! Both Macs may want the link at one moment, and one link must result
//! (links.rs). A call gives way to the peer's link hello in two places, and
//! then waits, for the registry's stall time or until its caller's
//! deadline, for the link the peer brings:
//!
//! - After step 1, when a connection of this process took a link hello of
//!   the peer meanwhile: no hello is sent.
//! - At step 2, when the server's config says EALREADY: the peer's own link
//!   hello is in flight, and the peer has the lower GID.
//!
//! A config that answers the hello says that the peer holds no other end
//! of the link between the two Macs over the route. One this process still
//! has up has no other end, and retires before the queue pair is created.
//!
//! A folder's lane is a channel on that link (cells/agent_client.rs), over
//! a region of shared memory the folder's extension maps (region.rs). The
//! extension still sends its own hello, with Attach and the link's ID,
//! through the Agent's relay, and the server draws the channel's number and
//! names it in its config. The Agent reads the number from that config as
//! it passes, never from the extension, which could name another folder's
//! channel, and opens the client's channel under it
//! (`links::Handle::attach_as`). An `Attachment` is that folder's place:
//! made with its region, bound to the channel once the config is known,
//! and detached when its host lets it go. From the moment it is made until
//! it is detached it holds its link (`links::Handle::hold`), so the link
//! does not retire under it when another folder's channel, the last one
//! open, is detached before this one is bound.
//!
//! A folder bound through its relay also gets a bell: two datagram sockets,
//! one the folder's channel keeps and the link's thread watches, and one
//! the relay passes to the extension (`Attachment::bind`). The extension
//! sends a datagram on it when it pushes a request while the link's thread
//! naps or sleeps, which ends the wait (region.rs, "The ring").
//!
//! The host reaches all of this through the entry points at the end of the
//! file (Core/RotorFSCore.h): RotorFSLinkAttach ensures the link and makes
//! the folder's attachment, RotorFSLinkBind and the relay the attachment is
//! given to (relay.rs) bind it, RotorFSLinkWake wakes the link's thread,
//! RotorFSLinkDetach lets the attachment go, and RotorFSLinkProved answers
//! whether a route needs no proof of its own.
use crate::{
    big_endian::{put_u32, u32_at},
    cache,
    cells::agent_client,
    channel::{self, ChannelIo, ChannelTable},
    control::set_nonblocking,
    endpoint,
    fence::Fence,
    helper, link_watch,
    links::{self, Attempt, Handle, Key, Limit, Registry},
    protocol, queue,
    region::{self, Region},
    resources,
    route_probe::{Connect, LINK as PINNED, Link as Pinned},
    server_route,
};
use std::{
    cell::Cell,
    ffi::{CStr, CString, c_char, c_int, c_void},
    mem,
    os::fd::{AsFd, OwnedFd},
    ptr,
    sync::{Arc, Mutex, PoisonError, atomic::AtomicI32},
};

const HELLO: usize = size_of::<protocol::TLShareHelloWire>();
const CONFIG: usize = size_of::<protocol::TLShareConfigWire>();
/// How long the host may take to open the channel, and how long the hello,
/// the exchange and the proof may take together, in seconds: a server gives
/// a query's exchange and proof two seconds. Each ends sooner at the
/// caller's deadline (`Host::deadline`).
const CONNECT_SECONDS: f64 = 2.;
const HELLO_SECONDS: f64 = 2.;
/// The slots of a folder's region and their length: a client lane's slab.
const REGION_SLOTS: u16 = cache::SLOTS as u16;
const REGION_SLOT: usize = protocol::TLShareCellSlotBytes as usize;
const _: () = assert!(REGION_SLOTS == 2468 && REGION_SLOT == 69_632);

/// The peer a link goes to, the route it takes, and the share whose port
/// its link hello is sent to.
pub(crate) struct Peer<'a> {
    /// The fingerprint of the certificate the peer's TLS sessions present:
    /// 64 hexadecimal digits, in either case.
    pub(crate) fingerprint: &'a [u8; 64],
    /// The RDMA device of this Mac the link's queue pair is created on, and
    /// its GID there.
    pub(crate) device: &'a CStr,
    pub(crate) local: [u8; 16],
    /// The GID of the peer's port.
    pub(crate) remote: [u8; 16],
    /// A share of the peer that this Mac's certificate is trusted on, and
    /// the trust: the link hello's admission is that share's.
    pub(crate) share: [u8; 16],
    pub(crate) trust: [u8; 16],
}
impl Peer<'_> {
    /// The key of the link to this peer over this route, or None for a
    /// fingerprint that is not 64 hexadecimal digits or a GID that is none.
    pub(crate) fn key(&self) -> Option<Key> {
        key(self.fingerprint, &self.local, &self.remote)
    }
}
/// The key of the link between this Mac and the peer whose certificate has
/// `fingerprint`, from this Mac's GID `local` to the peer's GID `remote`:
/// the fingerprint in lower case, as a server keeps its own. A share's
/// server builds the same key from a hello of that peer, whose GIDs are the
/// peer's as the client and this Mac's as the server (server/connection.rs),
/// so one link is found from both sides. The peer keeps the link under the
/// mirror image: this Mac's fingerprint, and the two GIDs the other way
/// round. None for a fingerprint that is not 64 hexadecimal digits or a GID
/// that is none.
pub(crate) fn key(fingerprint: &[u8; 64], local: &[u8; 16], remote: &[u8; 16]) -> Option<Key> {
    if !fingerprint.iter().all(u8::is_ascii_hexdigit)
        || !protocol::gid_valid(local)
        || !protocol::gid_valid(remote)
    {
        return None;
    }
    let mut fingerprint = *fingerprint;
    fingerprint.make_ascii_lowercase();
    Some(Key {
        fingerprint,
        local: *local,
        remote: *remote,
    })
}

/// The host's side of a link hello: its channels, and the one it opens.
pub(crate) struct Host<'a> {
    pub(crate) io: ChannelIo,
    /// Nonzero once the host wants the call to end. It ends this call's
    /// waits, and those of no other call for the same link.
    pub(crate) stop: &'a AtomicI32,
    /// The time of the registry's clock, in seconds, by which the call's
    /// waits end, with ETIMEDOUT: the connect, the hello, the exchange and
    /// the proof, the wait for another call that makes the link, and the
    /// wait for the link the peer brings. Infinite for none.
    pub(crate) deadline: f64,
    /// Opens a channel to the share's port, pinned to the peer's
    /// fingerprint, before the deadline it is given, in seconds of the raw
    /// monotonic clock: a channel the host retains for the caller, which
    /// cancels and releases it, or an errno. It is called only when a link
    /// has to be made.
    pub(crate) connect: &'a dyn Fn(f64) -> Result<*mut c_void, c_int>,
}

/// The route this Mac has proved to the peer whose certificate has
/// `fingerprint`, in either case, from its RDMA device `device`: the key of
/// the link that is up there in `registry`, whichever Mac made it, so a
/// probe of the route needs no queue pair of its own. None when none is
/// up.
pub(crate) fn route(registry: &Registry, fingerprint: &[u8], device: &CStr) -> Option<Key> {
    registry.route(fingerprint, device)
}

/// The link between this Mac and `peer` over the peer's route, in
/// `registry`: the one that is up, whichever Mac made it, or a new one,
/// made with a link hello over a channel `host` opens, or the one the peer
/// brings when this call gives way to the peer's link hello. `open` creates
/// the link's queue pair on a device and its GID, as
/// `endpoint::create_link` does, and is called only once the peer's server
/// answered the hello.
///
/// One call at a time settles the link to a peer over a route. A call that
/// finds another at it waits for that one and returns the same link, or
/// the same error, and neither its `host` nor its `open` is called. The
/// host's stop and deadline are this call's own: a call that waited for one
/// which its own stop or deadline ended takes no error from it, and makes
/// the link itself.
///
/// A link that is new has no channel, and retires if none is attached
/// within the registry's time for a first channel, unless it is held
/// (`links::Handle::hold`). A link may retire at any moment after this
/// returns it; a hold or `attach_as` then fails with what retired it.
///
/// EINVAL is a peer whose fingerprint is not 64 hexadecimal digits, whose
/// GIDs are not GIDs, or whose share or trust is zero. EACCES is a channel
/// whose TLS peer presents another fingerprint. ETIMEDOUT is a call that
/// gave way to the peer's link hello and saw no link come within the
/// registry's stall time, and any wait of a call that reached the host's
/// deadline. EINTR is a call whose host wanted it to end. A nonzero status of the server's config, other
/// than EALREADY, is returned as it is: EACCES for a certificate the share
/// does not trust, ENODEV for a server that could not create its queue
/// pair. ENODEV is also this Mac's own device when its port is off for
/// folders (`inventory::off`). EPROTO is a config that is not a link's. ENOMEM is a queue pair
/// this Mac's device refused because the port's are all taken, and nothing
/// else (`endpoint::creation_error`): any other step's ENOMEM is ENOBUFS.
/// Any other error is the step's that failed: the
/// channel's, the queue pair's creation, the exchange, the proof, or the
/// adoption (`links::Attempt::adopt`).
pub(crate) fn ensure(
    registry: &'static Registry,
    peer: &Peer<'_>,
    host: &Host<'_>,
    open: impl FnOnce(&CStr, &[u8; 16]) -> endpoint::Setup,
) -> Result<Arc<Handle>, c_int> {
    let key = peer.key().ok_or(libc::EINVAL)?;
    if peer.share == [0; 16] || peer.trust == [0; 16] {
        return Err(libc::EINVAL);
    }
    // This Mac makes no link from a port the user turned off for folders,
    // and asks the peer for none.
    if crate::inventory::off(peer.device.to_bytes()) {
        return Err(libc::ENODEV);
    }
    let limit = Limit {
        stop: host.stop,
        deadline: host.deadline,
    };
    let link = registry.ensure(key, &limit, |attempt| make(attempt, &key, peer, host, open))?;
    // The port may have gone off while the link was made, after the ports
    // that went off had their links retired: the set is in force before
    // those links are listed, so a link is either in that list or seen
    // here.
    if crate::inventory::off(peer.device.to_bytes()) {
        link.retire(libc::ENETDOWN);
        return Err(libc::ENODEV);
    }
    Ok(link)
}

/// A queue pair that is not a link's yet: its resources are destroyed when
/// this drops, unless the registry took them.
struct Created(endpoint::Setup);
impl Drop for Created {
    fn drop(&mut self) {
        let owner = mem::replace(&mut self.0.created.owner, ptr::null_mut());
        if !owner.is_null() {
            // SAFETY: the unique owner creation returned, taken once; the
            // exchange and the proof that borrowed its view have returned.
            resources::retire(*unsafe { Box::from_raw(owner) });
        }
    }
}

/// The link hello to `peer`: the share and the trust, the flags of a link
/// hello, the two GIDs, and no link ID.
fn hello(peer: &Peer<'_>) -> [u8; HELLO] {
    let flags = protocol::TLShareFlagAccessQuery
        | protocol::TLShareFlagRequireRDMA
        | protocol::TLShareFlagLink;
    let mut hello = [0; HELLO];
    put_u32(&mut hello, 0, protocol::TLShareHelloMagic as u32);
    put_u32(&mut hello, 4, protocol::TLShareProtocolVersion as u32);
    put_u32(&mut hello, 8, flags as u32);
    hello[16..32].copy_from_slice(&peer.share);
    hello[32..48].copy_from_slice(&peer.trust);
    hello[96..112].copy_from_slice(&peer.local);
    hello[112..128].copy_from_slice(&peer.remote);
    hello
}
/// The ID of the link a server's answer to the link hello `hello` names.
/// The answer is a query's (route_probe.rs, config_valid) with three
/// differences: it names the RDMA transport, the cells of a link in place
/// of TCP's frames, and a link ID that is not zero. Like a query's it has
/// no status, no channel, no session, no access beyond read-write, a name,
/// and the share and trust the hello named. A nonzero status is the error
/// (`refusal`); EPROTO is an answer that is not valid otherwise.
fn answered(config: &[u8; CONFIG], hello: &[u8; HELLO]) -> Result<[u8; 16], c_int> {
    let name = u32_at(config, 32);
    let link: [u8; 16] = config[36..52].try_into().unwrap();
    let valid = u32_at(config, 0) as u64 == protocol::TLShareConfigMagic as u64
        && u32_at(config, 4) as u64 == protocol::TLShareProtocolVersion as u64
        && u32_at(config, 8) == 0
        && u32_at(config, 116) as u64 == protocol::TLShareTransportRDMA as u64
        && u32_at(config, 120) == 0
        && link != [0; 16]
        && u32_at(config, 12) as u64 & !(protocol::TLShareFlagReadWrite as u64) == 0
        && u32_at(config, 16) as u64 == protocol::TLShareCellBytes as u64
        && u32_at(config, 20) as u64 == protocol::TLShareCellReceiveDepth as u64
        && u32_at(config, 24) as u64 == protocol::TLShareMaximumRetries as u64
        && u32_at(config, 28) as u64 == protocol::TLShareAckEveryBatches as u64
        && name > 0
        && name as u64 <= protocol::SHARE_NAME_BYTES as u64
        && config[124..140] == hello[16..32]
        && config[140..156] == hello[32..48]
        && config[156..204].iter().all(|&b| b == 0);
    if valid {
        Ok(link)
    } else {
        Err(refusal(u32_at(config, 8)))
    }
}
/// The error of a config whose status is `status`: the status, when it is
/// an errno, and EPROTO for zero and for a status that is none.
fn refusal(status: u32) -> c_int {
    match c_int::try_from(status) {
        Ok(code) if code > 0 => code,
        _ => libc::EPROTO,
    }
}
/// Whether the TLS peer of `pinned` presents exactly `fingerprint`, which
/// is in lower case.
fn presents(pinned: &Pinned<'_>, fingerprint: &[u8; 64]) -> bool {
    let mut text = [0 as c_char; 65];
    // SAFETY: the host's retained channel and a 65-byte output.
    let copied = unsafe { (pinned.io.peer_fingerprint)(pinned.channel, text.as_mut_ptr()) };
    text[64] = 0;
    // SAFETY: a terminated buffer.
    let presented = unsafe { CStr::from_ptr(text.as_ptr()) };
    copied == 0 && presented.to_bytes().eq_ignore_ascii_case(fingerprint)
}
/// Makes the link under `key`, the steps of the module's description: the
/// link, or None when the attempt gave way to the peer's link hello.
///
/// ENOMEM is the device's refusal of the link's queue pair
/// (`endpoint::creation_error`), and nothing else. Any other step that
/// reports ENOMEM, the host's connect, a transfer, the peer's status, the
/// proof's posts or the link's thread, did not ask the port for a queue
/// pair: its error is ENOBUFS here.
fn make(
    attempt: &Attempt,
    key: &Key,
    peer: &Peer<'_>,
    host: &Host<'_>,
    open: impl FnOnce(&CStr, &[u8; 16]) -> endpoint::Setup,
) -> Result<Option<Arc<Handle>>, c_int> {
    let refused = Cell::new(false);
    match steps(attempt, key, peer, host, open, &refused) {
        Err(libc::ENOMEM) if !refused.get() => Err(libc::ENOBUFS),
        made => made,
    }
}
/// The steps of `make`. `refused` is set when the device refused the queue
/// pair with ENOMEM.
fn steps(
    attempt: &Attempt,
    key: &Key,
    peer: &Peer<'_>,
    host: &Host<'_>,
    open: impl FnOnce(&CStr, &[u8; 16]) -> endpoint::Setup,
    refused: &Cell<bool>,
) -> Result<Option<Arc<Handle>>, c_int> {
    // The caller's deadline ends each wait from here on: a call that has
    // none left opens no channel.
    let channel = (host.connect)(queue::monotonic() + CONNECT_SECONDS.min(attempt.left()))?;
    if channel.is_null() {
        return Err(libc::EIO);
    }
    // Cancelled and released when this returns, however it returns.
    let pinned = Pinned {
        io: &host.io,
        channel,
        stop: host.stop,
    };
    if !presents(&pinned, &key.fingerprint) {
        return Err(libc::EACCES);
    }
    // A connection of this process took the peer's link hello while the
    // channel was opened: the link is the peer's to bring.
    if attempt.yielded() {
        return Ok(None);
    }
    let hello = hello(peer);
    let deadline = queue::monotonic() + HELLO_SECONDS.min(attempt.left());
    let mut config = [0; CONFIG];
    pinned.write(&hello, deadline)?;
    pinned.read(&mut config, deadline)?;
    let id = match answered(&config, &hello) {
        // The peer's own link hello is in flight, and goes on.
        Err(libc::EALREADY) => return Ok(None),
        answered => answered?,
    };
    // The peer answered, so it holds no other end of the link over this
    // route, and only now is there a queue pair to create: the link this
    // process still had up has no other end, and gives its queue pair up
    // first.
    attempt.accepted();
    let mut created = Created(open(peer.device, &peer.local));
    let setup = &created.0;
    if setup.error != 0 {
        let error = endpoint::creation_error(setup);
        refused.set(error == libc::ENOMEM);
        return Err(error);
    }
    // From here until the link retires, the link watcher fences the queue
    // pair once its device loses its peer: it registers while the queue
    // pair is still in INIT.
    let fence = Arc::new(Fence::new());
    let watch = (!setup.name.is_null()).then(|| {
        // SAFETY: the name lives as long as the owner's device list.
        let device = unsafe { CStr::from_ptr(setup.name) };
        link_watch::watch(device.to_bytes(), &fence)
    });
    let mut proof = [0; 80];
    // SAFETY: the new queue pair's resources, which this call alone posts
    // on and polls until the proof returns, the live channel, and the
    // fence, which outlives the step.
    let proven = unsafe {
        server_route::over(
            (&raw const pinned).cast_mut().cast(),
            &PINNED,
            &setup.created.view,
            &fence,
            &setup.peer,
            &hello,
            deadline,
            None,
            |route| {
                route.exchange(false)?;
                route.prove(false, &mut proof)
            },
        )
    };
    helper::zero(&mut proof);
    proven?;
    // The proof's receive and send completed, so the queue pair has no
    // posted work, and the server's end has its first receives posted: it
    // wrote Accepted after it adopted its end.
    let setup = mem::take(&mut created.0);
    attempt
        .adopt(peer.device, id, setup, fence, watch)
        .map(Some)
}

/// Where an attachment is.
struct State {
    /// Cancellation belongs to the Agent, outside the shared region.
    advice: Option<Arc<std::sync::atomic::AtomicBool>>,
    /// The attachment holds its link: it was not detached.
    held: bool,
    /// The region's name is still linked.
    linked: bool,
    /// The number of the channel the attachment is bound to.
    bound: Option<u32>,
    /// Zero, or what failed the attachment.
    failed: c_int,
}
/// What a bind leaves for the folder's extension, which the relay that bound
/// the folder passes it (relay.rs).
pub(crate) struct Passed {
    /// The write end of a pipe whose read end the folder's channel keeps.
    /// The extension keeps it for as long as it maps the link's slab and
    /// writes nothing to it, so the Agent's end reads the end of its
    /// stream once the extension unmapped the slab, or its process is
    /// gone, or the end never reached it. Only then does the link post
    /// receives again in the slots the folder held. None for a write lane,
    /// whose extension maps no slab.
    pub(crate) token: Option<OwnedFd>,
    /// The extension's end of the folder's bell, if the bind made one.
    pub(crate) bell: Option<OwnedFd>,
}
/// A pipe for `Passed::token`: the Agent's read end, which does not block,
/// then the extension's write end. Neither passes to a program the process
/// starts.
pub(crate) fn pipe() -> Result<(OwnedFd, OwnedFd), c_int> {
    use std::os::fd::FromRawFd;
    let mut ends = [0 as c_int; 2];
    // SAFETY: room for the two descriptors.
    if unsafe { libc::pipe(ends.as_mut_ptr()) } != 0 {
        return Err(errno::errno().0);
    }
    // SAFETY: pipe returned these descriptors, which nothing else owns.
    let (read, write) = unsafe { (OwnedFd::from_raw_fd(ends[0]), OwnedFd::from_raw_fd(ends[1])) };
    for end in [&read, &write] {
        rustix::io::fcntl_setfd(end, rustix::io::FdFlags::CLOEXEC)
            .map_err(|error| error.raw_os_error())?;
    }
    set_nonblocking(read.as_fd())?;
    Ok((read, write))
}

/// One folder's place on a link: the region its extension maps, and, once
/// bound, its channel on the link (RotorFSLinkFolder in
/// Core/RotorFSCore.h).
pub struct Attachment {
    link: Arc<Handle>,
    region: Arc<Region>,
    name: CString,
    /// The attachment is a write lane's (`create_writer`): its channel
    /// opens writes only and hands the extension no cell.
    writes: bool,
    /// A leaf lock for the link's thread: no channel takes it.
    state: Mutex<State>,
    /// The binds that began (`bind`), each counted before it takes the
    /// state.
    #[cfg(test)]
    binds: std::sync::atomic::AtomicU32,
}
impl Attachment {
    /// A folder's attachment to `link`: holds the link, until the
    /// attachment is detached, and creates the folder's region as the
    /// shared memory object `name`, which must not exist, in the state
    /// pending. The folder's extension maps it by that name and its length
    /// (`region_bytes`), which its credential carries with the link's ID.
    /// The error is what retired the link, when it retired before it could
    /// be held, and `Region::create`'s otherwise: nothing is held then.
    #[cfg(test)]
    pub(crate) fn create(link: Arc<Handle>, name: &CStr) -> Result<Self, c_int> {
        Self::make(link, name, false)
    }
    /// The attachment of a folder's write lane to `link`, as `create` makes
    /// a folder's: its channel opens writes only (`Client::writing`), so
    /// the link adds no extent for it, and its bind makes no pipe and
    /// leaves the extension no slab to map.
    #[cfg(test)]
    pub(crate) fn create_writer(link: Arc<Handle>, name: &CStr) -> Result<Self, c_int> {
        Self::make(link, name, true)
    }
    fn make(link: Arc<Handle>, name: &CStr, writes: bool) -> Result<Self, c_int> {
        link.hold()?;
        let region = match Region::create(name, REGION_SLOTS, REGION_SLOT) {
            Ok(region) => region,
            Err(code) => {
                // The answer is the link's own state, which the caller reads.
                let _ = link.leave(None);
                return Err(code);
            }
        };
        Ok(Self {
            link,
            region: Arc::new(region),
            name: name.to_owned(),
            writes,
            state: Mutex::new(State {
                advice: None,
                held: true,
                linked: true,
                bound: None,
                failed: 0,
            }),
            #[cfg(test)]
            binds: std::sync::atomic::AtomicU32::new(0),
        })
    }
    /// The attachment's link, whose ID the extension's hello names.
    pub(crate) fn link(&self) -> &Arc<Handle> {
        &self.link
    }
    /// Whether the attachment is a write lane's, whose extension maps no
    /// slab.
    pub(crate) fn writes(&self) -> bool {
        self.writes
    }
    #[cfg(test)]
    pub(crate) fn advice_stop(&self) -> Option<Arc<std::sync::atomic::AtomicBool>> {
        self.state
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .advice
            .clone()
    }
    /// The length of the region, which the extension maps it with.
    pub(crate) fn region_bytes(&self) -> usize {
        self.region.bytes()
    }
    /// Binds the attachment to the channel that `config` names: the config
    /// the server sent in answer to the hello of the folder's extension, as
    /// the Agent saw it pass. The config must be this build's, with no
    /// status, for the RDMA transport, on this attachment's link, with a
    /// channel number. The folder's client channel is then opened on the
    /// link under that number, the region reads attached, and the region's
    /// name is unlinked: the extension mapped it before it sent its hello.
    ///
    /// Anything else fails the attachment, which gives its hold on the link
    /// back: the region reads failed, with the error, and its name is
    /// unlinked. The link stays for the folders on it.
    /// The error is the config's status when it has one, as ESTALE for a
    /// link the server no longer has; EPROTO for a config that is not as
    /// above; and what `links::Handle::attach_as` refuses the channel with.
    /// A failed attachment returns the same error again, and one that is
    /// bound returns EALREADY and stays bound. One that was detached
    /// returns ECANCELED.
    ///
    /// A bind that succeeds also makes the pipe by which the Agent learns
    /// that the folder's extension let the link's slab go (`Passed`).
    ///
    /// With `bell`, the bind also makes the folder's bell: a pair of
    /// datagram sockets, whose Agent's end goes to the folder's channel and
    /// is watched by the link's thread under the channel's number, and whose
    /// other end it returns, for the caller to hand the folder's extension
    /// (relay.rs). A bell that cannot be made leaves the folder without
    /// one, which fails nothing: the extension then rings nothing.
    pub(crate) fn bind(&self, config: &[u8; CONFIG], bell: bool) -> Result<Passed, c_int> {
        #[cfg(test)]
        self.binds.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        if state.failed != 0 {
            return Err(state.failed);
        }
        if state.bound.is_some() {
            return Err(libc::EALREADY);
        }
        let mut extension = None;
        let mut token = None;
        let attached = self.named(config).and_then(|channel| {
            // A write lane's extension maps no slab, so no pipe says when
            // it let one go.
            let held = if self.writes {
                None
            } else {
                let (held, passed) = pipe()?;
                token = Some(passed);
                Some(held)
            };
            let agent = bell
                .then(|| self.bell(channel))
                .flatten()
                .map(|(agent, other)| {
                    extension = Some(other);
                    agent
                });
            let region = Arc::clone(&self.region);
            #[cfg(not(test))]
            let client = agent_client::Client::new(region, channel, agent)?;
            // A test's channel waits on the slowed clock (clock_hooks.rs),
            // so its stall is a hang guard: a test's extension feeds a
            // write from a thread that may run late.
            #[cfg(test)]
            let client = agent_client::Client::timed(region, channel, agent_client::SLOWED, agent)?;
            let client = match held {
                Some(held) => client.holding(held),
                None => client.writing(),
            };
            self.link.attach_as(channel, Box::new(client))?;
            Ok(channel)
        });
        match attached {
            Ok(channel) => state.bound = Some(channel),
            Err(code) => {
                state.failed = code;
                // After the channel's own word, if it was made: a channel
                // the link refused was dropped, and read detached.
                self.region
                    .set_state(region::TLRegionStateFailed, code as u32);
                // It opens no channel any more, so it holds its link no
                // longer: the link retires here if nothing else is on it.
                if mem::take(&mut state.held) {
                    let _ = self.link.leave(None);
                }
            }
        }
        self.unlink(&mut state);
        match (state.failed, token) {
            (0, None) if !self.writes => Err(libc::EIO),
            (0, token) => Ok(Passed {
                token,
                bell: extension,
            }),
            (code, _) => Err(code),
        }
    }
    /// A descriptor of the slab of the attachment's link, for the folder's
    /// extension, which reads the cells of its reads there
    /// (`links::Handle::slab`).
    pub(crate) fn slab(&self) -> Result<OwnedFd, c_int> {
        self.link.slab()
    }
    /// A bell for the folder's channel `number`: two datagram sockets,
    /// neither of which blocks or passes to a program the process starts,
    /// the Agent's end first, which the link's thread watches under the
    /// channel's number. The extension's end raises no SIGPIPE when the
    /// Agent's is gone. None when any step fails: the folder has no bell.
    fn bell(&self, number: u32) -> Option<(OwnedFd, OwnedFd)> {
        use rustix::{
            io::{FdFlags, fcntl_setfd},
            net::{AddressFamily, SocketFlags, SocketType, socketpair, sockopt},
        };
        let (agent, extension) = socketpair(
            AddressFamily::UNIX,
            SocketType::DGRAM,
            SocketFlags::empty(),
            None,
        )
        .ok()?;
        for end in [&agent, &extension] {
            fcntl_setfd(end, FdFlags::CLOEXEC).ok()?;
            set_nonblocking(end.as_fd()).ok()?;
        }
        sockopt::set_socket_nosigpipe(&extension, true).ok()?;
        self.link.watch(agent.as_fd(), number).ok()?;
        Some((agent, extension))
    }
    /// The channel number `config` names on this attachment's link.
    fn named(&self, config: &[u8; CONFIG]) -> Result<u32, c_int> {
        if u32_at(config, 0) as u64 != protocol::TLShareConfigMagic as u64
            || u32_at(config, 4) as u64 != protocol::TLShareProtocolVersion as u64
        {
            return Err(libc::EPROTO);
        }
        let (status, channel) = (u32_at(config, 8), u32_at(config, 120));
        if status != 0 {
            return Err(refusal(status));
        }
        if u32_at(config, 116) as u64 != protocol::TLShareTransportRDMA as u64
            || config[36..52] != *self.link.id()
            || channel == 0
        {
            return Err(libc::EPROTO);
        }
        Ok(channel)
    }
    /// Binds the attachment as `bind` does, with `bell`, for the host: the
    /// extension's end of the folder's bell, if one was made, or the errno.
    /// ESTALE says that the server no longer has the link, which is then
    /// of no use to any folder on it: the link is retired with ESTALE, so
    /// that the next call of `ensure` for its peer and route makes a new
    /// one, and every other folder on it reads lost.
    ///
    /// The config answers a hello the folder's extension wrote, and a
    /// server answers ESTALE to any hello that names a link it has not:
    /// the relay that calls this passed the hello on only because it named
    /// this attachment's link, by its route and its ID (relay.rs). A caller
    /// that binds a config from anywhere else owes the same check.
    pub(crate) fn bind_or_retire(
        &self,
        config: &[u8; CONFIG],
        bell: bool,
    ) -> Result<Passed, c_int> {
        self.bind(config, bell).inspect_err(|&code| {
            if code == libc::ESTALE {
                // A link that already retired stays as it retired.
                self.link.retire(libc::ESTALE);
            }
        })
    }
    /// Lets the folder's place go, once: the attachment gives its hold on
    /// the link back, with its channel if it was bound, and the link
    /// retires if that left it with no channel and no hold
    /// (`links::Handle::leave`). An attachment that was never bound reads
    /// detached. The region's name is unlinked if it still was linked. The
    /// attachment binds no more: a config that comes later is refused with
    /// ECANCELED.
    ///
    /// Any thread but the link's own may call this. It waits for the
    /// link's thread, as `links::Handle::detach` does.
    pub(crate) fn detach(&self) {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(stop) = state.advice.take() {
            stop.store(true, std::sync::atomic::Ordering::Release);
            self.region.advice_enable(false);
        }
        let channel = state.bound.take();
        // No channel was ever made: the extension that mapped the region
        // learns here that none will be.
        if channel.is_none() && state.failed == 0 {
            self.region.set_state(region::TLRegionStateDetached, 0);
        }
        if mem::take(&mut state.held) {
            // The lane drops a channel, which then reads detached, unless
            // the link or the channel itself ended it first. A link that
            // retired answers with what retired it.
            let _ = self.link.leave(channel);
        }
        if state.failed == 0 {
            state.failed = libc::ECANCELED;
        }
        self.unlink(&mut state);
    }
    /// Unlinks the region's name, once.
    fn unlink(&self, state: &mut State) {
        if mem::take(&mut state.linked) {
            let _ = region::unlink(&self.name);
        }
    }
}
impl Drop for Attachment {
    fn drop(&mut self) {
        self.detach();
    }
}

/// RotorFSLinkConfig: one folder's attachment as its host asks for it. Its
/// connect has a route probe's shape, so a host opens both kinds of channel
/// with one function.
#[repr(C)]
pub struct Config {
    pub address: *const c_char,
    pub port: u16,
    pub device: *const c_char,
    pub peer_fingerprint: *const c_char,
    pub local_gid: [u8; 16],
    pub remote_gid: [u8; 16],
    pub trust: [u8; 16],
    pub share: [u8; 16],
    pub region_name: *const c_char,
    pub channel_io: *const ChannelTable,
    pub context: *mut c_void,
    pub connect: Option<Connect>,
    pub stop: *const AtomicI32,
    /// The time of the raw monotonic clock, in seconds, by which the call
    /// returns, or zero for none.
    pub deadline: f64,
}
/// RotorFSLinkAttachment: what an attach hands its host.
#[repr(C)]
pub struct Attached {
    pub folder: *const Attachment,
    pub region_bytes: u64,
    pub link_id: [u8; 16],
}

core_layout! {
    RotorFSLinkConfig(Config): size 144, align 8 {
        address: 0,
        port: 8,
        device: 16,
        peerFingerprint = peer_fingerprint: 24,
        localGID = local_gid: 32,
        remoteGID = remote_gid: 48,
        trust: 64,
        share: 80,
        regionName = region_name: 96,
        channelIO = channel_io: 104,
        context: 112,
        connect: 120,
        stop: 128,
        deadline: 136,
    }
    RotorFSLinkAttachment(Attached): size 32, align 8 {
        folder: 0,
        regionBytes = region_bytes: 8,
        linkID = link_id: 16,
    }
}

/// Attaches a folder as `config` asks: ensures the link between this Mac
/// and the folder's peer over the route in `registry`, which is the one the
/// peer made when that is up, with a link hello over a channel the host's
/// connect opens if the link must be made, on a queue pair `open` creates,
/// and makes the folder's attachment to it, with its region under the name
/// the host chose. This is RotorFSLinkAttach, for a
/// registry and a creation of the caller's.
///
/// The attachment holds the link from here on. A link that retired between
/// the moment it was found and the moment it was held, as when its last
/// folder let go just then, is ensured again: the call makes one link at
/// most, and when the link it made itself has already retired, that is its
/// error.
///
/// The configuration's stop and deadline are this call's own
/// (`links::Limit`). With a deadline, every wait of the call ends by it,
/// with ETIMEDOUT: the connect, the hello, the exchange and the proof of a
/// link the call makes, its wait for another call that makes the link, and
/// its wait for the link the peer brings when it gave way. A link that is
/// up is taken whatever the deadline says, since nothing waits for it. The
/// deadline is a time of `registry`'s clock, which is the raw monotonic
/// clock for the process's registry.
///
/// EINVAL is a configuration that is incomplete: a missing address, port,
/// device, fingerprint, region name, channel table or connect, a
/// fingerprint that is not 64 bytes long, or an empty region name.
/// ENAMETOOLONG is a region name longer than `TLRegionNameBytes`. Both are
/// answered before any channel is opened. Any other error is `ensure`'s or
/// `Attachment::create`'s; after the latter the link stays, and retires if
/// nothing attaches to it. ENOMEM is `ensure`'s alone, a port with no queue
/// pair to give: what retired a link, and a region that could not be
/// created, read ENOBUFS in its place.
///
/// # Safety
/// `config`'s strings are null or terminated and its channel table is null
/// or readable, all for as long as the call lasts, and its connect takes
/// its context.
pub(crate) unsafe fn attach(
    registry: &'static Registry,
    config: &Config,
    open: impl FnOnce(&CStr, &[u8; 16]) -> endpoint::Setup,
) -> Result<Attached, c_int> {
    // SAFETY: the caller's configuration, as for this call.
    unsafe { attach_as(registry, config, open, false) }
}
/// Attaches a folder's write lane as `attach` attaches a folder, with an
/// attachment whose channel opens writes only (`Attachment::create_writer`).
/// This is RotorFSLinkAttachWriter, for a registry and a creation of the
/// caller's. The link is the one the folder's read lane on the same route
/// is on, which is up.
///
/// # Safety
/// As for `attach`.
pub(crate) unsafe fn attach_writer(
    registry: &'static Registry,
    config: &Config,
    open: impl FnOnce(&CStr, &[u8; 16]) -> endpoint::Setup,
) -> Result<Attached, c_int> {
    // SAFETY: the caller's configuration, as for this call.
    unsafe { attach_as(registry, config, open, true) }
}
unsafe fn attach_as(
    registry: &'static Registry,
    config: &Config,
    open: impl FnOnce(&CStr, &[u8; 16]) -> endpoint::Setup,
    writes: bool,
) -> Result<Attached, c_int> {
    if config.address.is_null()
        || config.device.is_null()
        || config.peer_fingerprint.is_null()
        || config.region_name.is_null()
        || config.port == 0
    {
        return Err(libc::EINVAL);
    }
    // SAFETY: the caller's terminated strings.
    let (device, fingerprint, name) = unsafe {
        (
            CStr::from_ptr(config.device),
            CStr::from_ptr(config.peer_fingerprint),
            CStr::from_ptr(config.region_name),
        )
    };
    let fingerprint: &[u8; 64] = fingerprint
        .to_bytes()
        .try_into()
        .map_err(|_| libc::EINVAL)?;
    // SAFETY: the caller's readable table, or null.
    let io = unsafe { config.channel_io.as_ref() }
        .and_then(ChannelIo::complete)
        .ok_or(libc::EINVAL)?;
    let connect = config.connect.ok_or(libc::EINVAL)?;
    match name.to_bytes().len() {
        0 => return Err(libc::EINVAL),
        length if length > region::TLRegionNameBytes as usize => return Err(libc::ENAMETOOLONG),
        _ => {}
    }
    let dial = |deadline: f64| {
        let remaining = deadline - queue::monotonic();
        if remaining <= 0. {
            return Err(libc::ETIMEDOUT);
        }
        let mut error = 0;
        // SAFETY: the host's callback and context, the configuration's
        // terminated strings, and an exclusive error output.
        let channel = unsafe {
            connect(
                config.context,
                config.address,
                config.port,
                config.peer_fingerprint,
                channel::milliseconds(remaining, c_int::MAX),
                &mut error,
            )
        };
        if channel.is_null() {
            Err(channel::nonzero(error))
        } else {
            Ok(channel)
        }
    };
    let peer = Peer {
        fingerprint,
        device,
        local: config.local_gid,
        remote: config.remote_gid,
        share: config.share,
        trust: config.trust,
    };
    let host = Host {
        io,
        stop: helper::stop_flag(config.stop),
        // Zero is no deadline, and so is anything that is not a time.
        deadline: if config.deadline > 0. {
            config.deadline
        } else {
            f64::INFINITY
        },
        connect: &dial,
    };
    // The queue pair's creation, until this call has made its link.
    let open = Cell::new(Some(open));
    let attachment = loop {
        let link = ensure(registry, &peer, &host, |device, gid| {
            let open = open.take().expect("a call makes one link");
            open(device, gid)
        })?;
        match Attachment::make(Arc::clone(&link), name, writes) {
            // Nothing held the link, and it went before this call could
            // hold it.
            Err(code) if link.retired() == Some(code) => {
                let unmade = open.take();
                if unmade.is_none() {
                    return Err(endpoint::elsewhere(code));
                }
                open.set(unmade);
            }
            // No queue pair was asked for here, so this is never ENOMEM.
            created => break created.map_err(endpoint::elsewhere)?,
        }
    };
    let link_id = *attachment.link().id();
    let attachment = Arc::new(attachment);
    Ok(Attached {
        region_bytes: attachment.region_bytes() as u64,
        link_id,
        folder: Arc::into_raw(attachment),
    })
}

/// Ensures the link between this Mac and a folder's peer over a route, and
/// makes the folder's attachment to it (Core/RotorFSCore.h): 0 with `out` filled, or
/// the errno with `out` zeroed.
///
/// # Safety
/// `config` is null or a readable configuration whose pointers are null or
/// live until the call returns; `out` is null or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSLinkAttach(config: *const Config, out: *mut Attached) -> c_int {
    // SAFETY: the caller's arguments, as for this call.
    unsafe { link_attach(config, out, false) }
}
/// Ensures the link as RotorFSLinkAttach does, and makes the attachment of
/// a folder's write lane to it (Core/RotorFSCore.h): 0 with `out` filled,
/// or the errno with `out` zeroed.
///
/// # Safety
/// As for RotorFSLinkAttach.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSLinkAttachWriter(
    config: *const Config,
    out: *mut Attached,
) -> c_int {
    // SAFETY: the caller's arguments, as for this call.
    unsafe { link_attach(config, out, true) }
}
/// RotorFSLinkAttach, or for `writes` RotorFSLinkAttachWriter.
///
/// # Safety
/// As for RotorFSLinkAttach.
unsafe fn link_attach(config: *const Config, out: *mut Attached, writes: bool) -> c_int {
    if out.is_null() {
        return libc::EINVAL;
    }
    // SAFETY: the caller's configuration, or null.
    let attached = match unsafe { config.as_ref() } {
        // SAFETY: the configuration's strings, its table and its connect,
        // which the caller keeps until this returns.
        Some(config) if writes => unsafe {
            attach_writer(links::process(), config, endpoint::create_link)
        },
        // SAFETY: the same.
        Some(config) => unsafe { attach(links::process(), config, endpoint::create_link) },
        None => Err(libc::EINVAL),
    };
    let (attached, code) = match attached {
        Ok(attached) => (attached, 0),
        Err(code) => (
            Attached {
                folder: ptr::null(),
                region_bytes: 0,
                link_id: [0; 16],
            },
            code,
        ),
    };
    // SAFETY: the caller's writable record.
    unsafe { out.write(attached) };
    code
}

/// Binds a folder's attachment to the channel that the server's config
/// names (Core/RotorFSCore.h): 0, or the errno, EINVAL for a null argument
/// or a length that is not a config's.
///
/// # Safety
/// `folder` is null or an attachment RotorFSLinkAttach handed out that was
/// not detached; `config` is null or readable for `length` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSLinkBind(
    folder: *const Attachment,
    config: *const u8,
    length: usize,
) -> c_int {
    if folder.is_null() || config.is_null() || length != CONFIG {
        return libc::EINVAL;
    }
    // SAFETY: the caller's live attachment, and its config's bytes, copied
    // out before anything reads them.
    let (attachment, mut config) =
        unsafe { (&*folder, config.cast::<[u8; CONFIG]>().read_unaligned()) };
    // A host that binds with no relay has no way to hand the extension a
    // bell, so none is made.
    let code = attachment
        .bind_or_retire(&config, false)
        .map_or_else(|code| code, |_| 0);
    // The copy carried a session's ID and its secret.
    helper::zero(&mut config);
    code
}

/// Wakes the thread of a folder's link (Core/RotorFSCore.h).
///
/// # Safety
/// `folder` is null or an attachment RotorFSLinkAttach handed out that was
/// not detached.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSLinkWake(folder: *const Attachment) {
    // SAFETY: the caller's live attachment, or null.
    if let Some(attachment) = unsafe { folder.as_ref() } {
        attachment.link.wake();
    }
}

#[cfg(test)]
pub(crate) type AdviceStarter = fn(
    std::sync::Weak<Region>,
    &CStr,
    &CStr,
    Arc<std::sync::atomic::AtomicBool>,
    Option<crate::kernel_advice::AdviceEnabled>,
) -> bool;

#[cfg(test)]
thread_local! {
    static TEST_ADVICE_STARTER: std::cell::Cell<Option<AdviceStarter>> =
        const { std::cell::Cell::new(None) };
}

#[cfg(test)]
pub(crate) struct AdviceStarterGuard(Option<AdviceStarter>);

#[cfg(test)]
impl AdviceStarterGuard {
    pub(crate) fn install(starter: AdviceStarter) -> Self {
        let previous = TEST_ADVICE_STARTER.with(|cell| cell.replace(Some(starter)));
        Self(previous)
    }
}

#[cfg(test)]
impl Drop for AdviceStarterGuard {
    fn drop(&mut self) {
        TEST_ADVICE_STARTER.with(|cell| cell.set(self.0));
    }
}

/// Starts the Agent's worker after the mount is confirmed. All filesystem
/// calls happen on the worker thread, including checking for access.
///
/// # Safety
/// The caller lends a live attachment and terminated strings for this call.
/// `read_ahead`, when `Some`, must remain valid to call from any thread for
/// the lifetime of the process.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSLinkStartAdvice(
    folder: *const Attachment,
    path: *const c_char,
    source: *const c_char,
    read_ahead: Option<crate::kernel_advice::AdviceEnabled>,
) -> bool {
    if folder.is_null() || path.is_null() || source.is_null() {
        return false;
    }
    // SAFETY: the caller's attachment and strings stay live through start.
    let (folder, path, source) =
        unsafe { (&*folder, CStr::from_ptr(path), CStr::from_ptr(source)) };
    if path.to_bytes().is_empty() || source.to_bytes().is_empty() {
        return false;
    }
    let mut state = folder.state.lock().unwrap_or_else(PoisonError::into_inner);
    if folder.writes
        || state.bound.is_none()
        || !state.held
        || state.failed != 0
        || state.advice.is_some()
    {
        return false;
    }
    let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
    state.advice = Some(Arc::clone(&stop));
    drop(state);
    #[cfg(test)]
    let starter = TEST_ADVICE_STARTER
        .with(|cell| cell.get())
        .unwrap_or(crate::kernel_advice::start);
    #[cfg(not(test))]
    let starter = crate::kernel_advice::start;
    if !starter(
        Arc::downgrade(&folder.region),
        path,
        source,
        Arc::clone(&stop),
        read_ahead,
    ) {
        let mut state = folder.state.lock().unwrap_or_else(PoisonError::into_inner);
        if state
            .advice
            .as_ref()
            .is_some_and(|current| Arc::ptr_eq(current, &stop))
        {
            state.advice = None;
        }
        return false;
    }
    true
}

/// Lets a folder's attachment go (Core/RotorFSCore.h).
///
/// # Safety
/// `folder` is null or an attachment RotorFSLinkAttach handed out, which
/// this call consumes: the caller uses it no more.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSLinkDetach(folder: *const Attachment) {
    if folder.is_null() {
        return;
    }
    // SAFETY: the reference RotorFSLinkAttach handed out, taken back once.
    // A relay the attachment was given to holds a reference of its own.
    let attachment = unsafe { Arc::from_raw(folder) };
    attachment.detach();
}

/// Whether a link between this Mac and a peer is up on a device, whichever
/// of the two made it, and its route (Core/RotorFSCore.h).
///
/// # Safety
/// The strings are null or terminated; each GID is null or writable for 16
/// bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSLinkProved(
    peer_fingerprint: *const c_char,
    device: *const c_char,
    local_gid: *mut u8,
    remote_gid: *mut u8,
) -> bool {
    if peer_fingerprint.is_null() || device.is_null() {
        return false;
    }
    // SAFETY: the caller's terminated strings.
    let (fingerprint, device) =
        unsafe { (CStr::from_ptr(peer_fingerprint), CStr::from_ptr(device)) };
    let Some(key) = route(links::process(), fingerprint.to_bytes(), device) else {
        return false;
    };
    for (out, gid) in [(local_gid, &key.local), (remote_gid, &key.remote)] {
        if !out.is_null() {
            // SAFETY: the caller's 16 writable bytes.
            unsafe { ptr::copy_nonoverlapping(gid.as_ptr(), out, gid.len()) };
        }
    }
    true
}

#[cfg(test)]
impl Attachment {
    /// Holds the attachment as a bind and a detach hold it, so that either
    /// waits until what this returns is dropped.
    pub(crate) fn hold(&self) -> impl Sized + '_ {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }
    /// How many binds began: one the test holds (`hold`) has begun.
    pub(crate) fn binds(&self) -> u32 {
        self.binds.load(std::sync::atomic::Ordering::SeqCst)
    }
}

#[cfg(test)]
#[path = "link_client_tests.rs"]
mod tests;
