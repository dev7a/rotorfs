//! One connection of a share server, from its hello to its end: admission,
//! the config, and what the connection serves. A query ends at its answer.
//! A session over TCP and the metadata sibling serve their requests on the
//! channel. An RDMA lane is a channel on a link (links.rs), the queue pair
//! its config names by the link's ID. Its hello carries Attach and names a
//! link that is up. The connection finds it under the fingerprint of its
//! own TLS peer and the hello's GIDs, and answers a config with the link's
//! ID. It creates no queue pair and runs no exchange and no proof: the link
//! was proved when it was made, to a peer with the same certificate. Which
//! end made the link does not matter: a link this process made with a link
//! hello of its own, for the folders it mounts from that peer, carries the
//! peer's sessions too. A lane's hello without Attach is refused: no lane
//! brings a queue pair of its own.
//!
//! The connection opens the session's channel on the link before it writes
//! Accepted, so a cell the client sends once it reads that finds its
//! channel open, and it detaches the channel when the session ends, however
//! it ends. It never fences the link: a link retires when its last channel
//! is detached, on a fault of its own, or when its link watch sets its
//! fence (links.rs), and a link that retires ends every channel on it, each
//! session as one whose lane failed.
//!
//! A link hello makes a link and no session. It is a query that requires
//! RDMA, and takes that query's path: the same route exchange and proof,
//! within the same two seconds, and the connection ends at Accepted. Four
//! things differ:
//!
//! - It is admitted on its trust's entry as no part of that entry's session
//!   (`Role::Link`), on the thread of its admission: the share must trust
//!   the certificate, as for any hello, and whether the trust has a session
//!   running on the share changes nothing, for the hello or for the
//!   session.
//! - The queue pair has a link's geometry, not a route proof's two frames.
//! - Its config names the cells of a link, the RDMA transport, a new link
//!   ID and channel 0: the link has no channel yet.
//! - The proved queue pair goes to the registry of links before Accepted is
//!   written, with no channel. The connection then waits for the peer to
//!   close its channel, which the peer does once it has adopted its own
//!   end, within the same two seconds. The link is up when the connection
//!   has ended, and retires if no channel is attached to it within the
//!   registry's time for a first channel.
//!
//! Two Macs keep one link over a route, for the folders each mounts from
//! the other, and either makes it. So a link hello asks the registry before
//! its connection creates a queue pair (`links::Registry::answer`):
//!
//! - This process's own link hello to that peer over that route is in
//!   flight, and this Mac's GID is the lower: the hello is refused, with
//!   EALREADY as its config's status and no queue pair created, and the
//!   peer waits for this process's link. With the higher GID the hello is
//!   taken, and this process's own call gives way.
//! - A link over that route is still up here: the peer lost its end. Every
//!   link under that key retires, each session on it as one whose lane
//!   failed and each folder mounted through it as lost, before the new
//!   queue pair is created.
use super::{
    owner::{Identity, Role, Server, credentials_equal},
    platform::{Channel, Transport},
};
use crate::{
    big_endian::put_u32, cells, endpoint, fence::Fence, filesystem, link_watch, links, protocol,
    queue::Stop, read, resources, server_operations, server_protocol::Hello, server_route,
};
use std::{
    alloc::{self, Layout},
    ffi::{CStr, c_int},
    mem::{self, MaybeUninit},
    os::fd::AsRawFd,
    ptr::{self, NonNull},
    sync::Arc,
};
struct Resources<'a> {
    server: &'a Server,
    /// The queue pair the connection created for a query: a link hello's
    /// until its proof makes a link of it, any other's until the connection
    /// ends.
    setup: endpoint::Setup,
    transport: Option<Transport>,
}
impl Drop for Resources<'_> {
    fn drop(&mut self) {
        if let Some(t) = self.transport.take() {
            // SAFETY: all synchronous CPU borrowers returned; the projection retains no owner.
            unsafe { (self.server.io.drop_transport)(t.native) };
        }
        if !self.setup.created.owner.is_null() {
            // SAFETY: connection exclusively owns the successful resource handle.
            // CPU borrowing ended; the resource module fences any failed DMA retirement.
            let owner = unsafe { Box::from_raw(self.setup.created.owner) };
            resources::retire(*owner);
        }
    }
}
/// A session's channel on a link: the link, the channel's number, and the
/// session's seat until its loop takes it. Dropping it detaches the
/// channel, which tells the link that nothing of the session uses its pool
/// any more: the session's loop, its front and its reads' helpers are over.
pub(super) struct Place {
    pub(super) link: Arc<links::Handle>,
    pub(super) number: u32,
    seat: Option<cells::server::Seat>,
}
impl Place {
    /// Opens a channel for a session on `link`, under the number the link
    /// draws: what `links::Handle::attach` refuses with, for a link that
    /// retired or carries as many channels as it can.
    pub(super) fn open(link: Arc<links::Handle>) -> Result<Self, c_int> {
        let (seat, end) = cells::server::channel(Arc::clone(link.pool()));
        let number = link.attach(Box::new(end))?;
        Ok(Self {
            link,
            number,
            seat: Some(seat),
        })
    }
    /// The session's place for its loop: its seat, once, and its link.
    pub(super) fn seated(&mut self) -> Option<server_operations::Place<'_>> {
        let seat = self.seat.take()?;
        Some(server_operations::Place {
            seat,
            link: &self.link,
        })
    }
}
impl Drop for Place {
    fn drop(&mut self) {
        // A seat no loop took leaves before the detach.
        self.seat = None;
        // A channel the link ended is detached all the same, and a link
        // that retired answers with what retired it.
        let _ = self.link.detach(self.number);
    }
}
/// The staging of one session's reads: memory for one read group's parts,
/// page-aligned for reads that bypass the cache, zeroed, and not
/// registered. Each session has its own, so sessions that share a link
/// prepare their reads side by side.
pub(super) struct Staging(NonNull<u8>);
impl Staging {
    const LAYOUT: Layout = match Layout::from_size_align(
        (protocol::TLShareDepth * protocol::TLSharePayloadBytes) as usize,
        16 << 10,
    ) {
        Ok(layout) => layout,
        Err(_) => panic!("a read group's staging has a layout"),
    };
    pub(super) fn new() -> Option<Self> {
        // SAFETY: a layout of nonzero size.
        NonNull::new(unsafe { alloc::alloc_zeroed(Self::LAYOUT) }).map(Self)
    }
}
impl Drop for Staging {
    fn drop(&mut self) {
        // SAFETY: the allocation new() made with this layout, which no
        // read uses any more.
        unsafe { alloc::dealloc(self.0.as_ptr(), Self::LAYOUT) };
    }
}
/// The read context of an RDMA lane's session: its own staging, the stop
/// flag of its projection, and the lane's stripe of each file. The slab is
/// the one its link's pool cuts, with the room the pool can grow into, which
/// the staging lies outside.
pub(super) fn read_context(
    link: &links::Handle,
    staging: &Staging,
    transport: &Transport,
    lanes: u32,
    lane: u32,
) -> read::ReadContext {
    let pool = link.pool();
    read::ReadContext {
        stop: Stop {
            own: transport.stop,
            process: ptr::null(),
        },
        slab: pool.at(0),
        slab_bytes: pool.reserve(),
        staging: staging.0.as_ptr(),
        staging_bytes: Staging::LAYOUT.size(),
        lanes,
        lane,
    }
}
/// The key of the links to the peer of `role`'s session over the route
/// `hello` names: the fingerprint of the certificate that peer's TLS
/// sessions present, and this Mac's GID and the peer's. The hello is the
/// peer's, so this Mac's GID is the server's and the peer's the client's:
/// the key is the one this process keeps a link it made to that peer under
/// (link_client.rs, `key`). None once the session's entry is gone.
pub(super) fn key(server: &Server, role: Role, hello: &Hello) -> Option<links::Key> {
    Some(links::Key {
        fingerprint: server.fingerprint(role)?,
        local: hello.server_gid(),
        remote: hello.client_gid(),
    })
}
/// Opens a channel on the link an attaching hello names, for the session
/// of `role`, whichever end made the link.
///
/// ESTALE says one thing: this server has no link under this connection's
/// fingerprint, the hello's GIDs and its link ID. None is up under them, or
/// the one that was has failed or retired before the channel was open: the
/// numbers a link draws are its own, so a link that is up refuses a channel
/// with EMFILE or not at all. The client's Agent answers ESTALE by retiring
/// its own end, with every folder on it, and makes a link again
/// (link_client.rs, `bind_or_retire`). So no other refusal reads ESTALE.
/// A link on a port the user turned off is still up, for the folders that
/// are being handed over from it, so its refusal is not ESTALE either.
/// Each of the others is this lane's own, and leaves the link to the folders
/// on it:
///
/// - EACCES is a role that is not admitted, or whose entry is gone: what
///   the grant refuses such a role with on any connection.
/// - EMFILE is a link that carries as many channels as it can.
pub(super) fn join(
    links: &links::Registry,
    server: &Server,
    role: Role,
    hello: &Hello,
) -> Result<Place, c_int> {
    if !server.admitted(role) {
        return Err(libc::EACCES);
    }
    let key = key(server, role, hello).ok_or(libc::EACCES)?;
    let link = links.find(&key, &hello.link()).ok_or(libc::ESTALE)?;
    // A link on a port the user turned off since it came up carries no new
    // channel. It stays up for the folders that are being handed over from
    // it, until the Agent retires the port's links
    // (RotorFSRetireFolderPorts), so the refusal is this lane's own.
    if link.off() {
        return Err(libc::ENETDOWN);
    }
    Place::open(link).map_err(|error| match error {
        libc::EMFILE => error,
        _ => libc::ESTALE,
    })
}
/// A new link's ID: random, and never zero, which names no link.
fn link_id(server: &Server) -> [u8; 16] {
    let mut id = [0; 16];
    while id == [0; 16] {
        random(server, &mut id);
    }
    id
}
#[allow(clippy::too_many_arguments)]
fn config(
    server: &Server,
    hello: &Hello,
    status: c_int,
    writable: bool,
    tcp: bool,
    query: bool,
    channel: u32,
    link: &[u8; 16],
    id: &[u8; 16],
    secret: &[u8; 32],
) -> [u8; size_of::<protocol::TLShareConfigWire>()] {
    let mut wire = [0; size_of::<protocol::TLShareConfigWire>()];
    // An RDMA lane's messages are cells of one length, and each end keeps a
    // fixed number of receives posted for them. Every other reply, to a TCP
    // session, the metadata sibling or a query, names the frames TCP
    // carries.
    let rdma = !query && !tcp;
    let (slot, depth) = if rdma {
        (
            protocol::TLShareCellBytes,
            protocol::TLShareCellReceiveDepth,
        )
    } else {
        (protocol::TLShareSlotBytes, protocol::TLShareDepth)
    };
    for (at, value) in [
        (0, protocol::TLShareConfigMagic as u64),
        (4, protocol::TLShareProtocolVersion as u64),
        (8, status as u64),
        (
            12,
            (if writable {
                protocol::TLShareFlagReadWrite as u64
            } else {
                0
            }) | if hello.metadata_only() {
                protocol::TLShareFlagMetadataOnly as u64
            } else {
                0
            },
        ),
        (16, slot as u64),
        (20, depth as u64),
        (24, protocol::TLShareMaximumRetries as u64),
        (28, protocol::TLShareAckEveryBatches as u64),
        (32, server.name.len() as u64),
        (
            116,
            if query {
                0
            } else if rdma {
                protocol::TLShareTransportRDMA as u64
            } else {
                protocol::TLShareTransportTCP as u64
            },
        ),
        (120, channel as u64),
    ] {
        put_u32(&mut wire, at, value as u32);
    }
    // The ID of the lane's link, zero in a reply that serves no RDMA lane.
    // No reply carries the share's size and free space: they go out only in
    // the STAT_FS reply to the trusted Mac's statfs request.
    wire[36..52].copy_from_slice(link);
    wire[52..52 + server.name.len()].copy_from_slice(&server.name);
    wire[124..140].copy_from_slice(&server.share);
    wire[140..156].copy_from_slice(&hello.trust());
    wire[156..172].copy_from_slice(id);
    wire[172..204].copy_from_slice(secret);
    wire
}
pub(super) fn reject(server: &Server, channel: Channel, trust: [u8; 16]) {
    let mut hello = Hello([0; size_of::<protocol::TLShareHelloWire>()]);
    hello.0[32..48].copy_from_slice(&trust);
    let wire = config(
        server,
        &hello,
        libc::EACCES,
        false,
        false,
        true,
        0,
        &[0; 16],
        &[0; 16],
        &[0; 32],
    );
    let deadline = server.clock() + crate::server::TLControlPhaseTimeoutSeconds as f64;
    // SAFETY: admission worker exclusively owns channel and lends a fixed response.
    let sent = unsafe { (server.io.write)(channel.0, wire.as_ptr(), wire.len(), deadline) };
    if sent == 0 {
        // SAFETY: same exclusive admission owner, no registry lock across I/O.
        unsafe { (server.io.finish)(channel.0, deadline) };
    }
}
pub(super) fn disconnected(server: &Server, role: Role) {
    let Role::Primary(r) = role else {
        return;
    };
    let mut state = server.lock();
    let Some(e) = state.resolve_mut(r) else {
        return;
    };
    if e.session.filesystem.is_none() {
        return;
    }
    if e.session.resumable {
        e.session.deadline = server.clock() + crate::server::TLShareResumeGraceSeconds as f64;
    } else {
        e.session.reset();
    }
}
struct Grant {
    filesystem: Option<Arc<filesystem::Session>>,
    writable: bool,
    new: bool,
    id: [u8; 16],
    secret: [u8; 32],
}
fn random(server: &Server, bytes: &mut [u8]) {
    // SAFETY: exclusive initialized output, synchronous system RNG.
    unsafe { (server.io.random)(bytes.as_mut_ptr(), bytes.len()) };
}
fn grant(
    server: &Server,
    role: Role,
    hello: &Hello,
    query: bool,
    tcp: bool,
    setup: c_int,
) -> Result<Grant, c_int> {
    let mut state = server.lock();
    if state.stopping {
        return Err(libc::EACCES);
    }
    let r = match role {
        Role::Primary(r) | Role::Lane(r, _) | Role::Metadata(r) | Role::Link(r) => r,
    };
    let e = state.resolve_mut(r).ok_or(libc::EACCES)?;
    let admitted = match role {
        Role::Primary(_) => e.admitted(r),
        Role::Lane(_, i) => Server::lane_authorized(e, r, i),
        Role::Metadata(_) => Server::metadata_authorized(e, r),
        // A link hello's role grants a link hello and nothing else: it
        // must never reach the session below.
        Role::Link(_) => e.authorized && hello.linking(),
    };
    if !admitted || !hello.valid(&server.share) {
        return Err(libc::EACCES);
    }
    if setup != 0 {
        return Err(setup);
    }
    if query {
        return Ok(Grant {
            filesystem: None,
            writable: server.writable,
            new: false,
            id: [0; 16],
            secret: [0; 32],
        });
    }
    if matches!(role, Role::Metadata(..)) {
        return Ok(Grant {
            filesystem: e.session.filesystem.clone(),
            writable: e.session.writable,
            new: false,
            id: e.session.identifier,
            secret: e.session.secret,
        });
    }
    if matches!(role, Role::Lane(..)) {
        // Lanes share the one authoritative filesystem. Their setup reply has
        // independent ephemeral credentials; it cannot resume a lane.
        let mut result = Grant {
            filesystem: e.session.filesystem.clone(),
            writable: e.session.writable,
            new: false,
            id: [0; 16],
            secret: [0; 32],
        };
        random(server, &mut result.id);
        random(server, &mut result.secret);
        return Ok(result);
    }
    let resume = hello.flags() as u64 & protocol::TLShareFlagResume as u64 != 0;
    if resume {
        let identity = Identity {
            trust: hello.trust(),
            fingerprint: e.identity.fingerprint,
        };
        if !tcp
            || e.session.filesystem.is_none()
            || !e.session.resumable
            || !e.session.identity.matches(&identity)
            || !credentials_equal(&e.session.identifier, &hello.identifier())
            || !credentials_equal(&e.session.secret, &hello.secret())
            || e.session.epoch != r.generation
        {
            return Err(libc::EACCES);
        }
    } else {
        e.session.reset();
        e.session.writable = hello.writable() && server.writable;
        let mut seed = [0; 8];
        random(server, &mut seed);
        e.session.filesystem = Some(Arc::new(filesystem::Session::new(
            server.root.as_raw_fd(),
            e.session.writable,
            u64::from_ne_bytes(seed),
        )?));
        random(server, &mut e.session.identifier);
        random(server, &mut e.session.secret);
        e.session.identity = e.identity;
        e.session.epoch = r.generation;
        e.session.resumable = !hello.striped();
    }
    e.session.deadline = 0.;
    Ok(Grant {
        filesystem: e.session.filesystem.clone(),
        writable: e.session.writable,
        new: !resume,
        id: e.session.identifier,
        secret: e.session.secret,
    })
}
pub(super) fn run(server: &Server, role: Role, channel: Channel, hello: Hello) {
    serve(links::process(), server, role, channel, hello);
}
/// Serves one connection, whose RDMA lane is a channel on a link of
/// `links`: the process's registry, or a test's own.
pub(super) fn serve(
    links: &'static links::Registry,
    server: &Server,
    role: Role,
    channel: Channel,
    hello: Hello,
) {
    let flags = hello.flags() as u64;
    let tcp = flags & protocol::TLShareFlagBulkTCP as u64 != 0;
    let query = flags & protocol::TLShareFlagAccessQuery as u64 != 0;
    let routes = query && flags & protocol::TLShareFlagRouteList as u64 != 0;
    let rdma = !tcp && (!query || flags & protocol::TLShareFlagRequireRDMA as u64 != 0);
    // An RDMA lane, which serves a session's cells on the link its hello
    // names: a lane's hello without Attach is one the grant refuses
    // (`Hello::valid`). A query's queue pair proves a route and serves
    // nothing, unless the query is a link hello: then the proved queue pair
    // becomes a link with no channel.
    let lane = rdma && !query;
    let attach = lane && hello.attach();
    let linking = rdma && query && hello.linking();
    let mut resource = Resources {
        server,
        setup: endpoint::Setup::default(),
        transport: None,
    };
    // A link hello's place in the registry of links, from before its queue
    // pair is created until the connection has ended.
    let mut answering = None;
    // The session's channel on its link, which goes before the projection
    // when the connection ends.
    let mut place = None;
    let mut route_list = [0; size_of::<protocol::TLShareRDMARouteListWire>()];
    let mut setup_error = 0;
    if server.admitted(role) && routes {
        // SAFETY: the live channel the query arrived on, and one complete
        // fixed route-list record the inventory initializes.
        if unsafe { (server.io.routes)(channel.0, route_list.as_mut_ptr()) } != 0 {
            setup_error = libc::ENODEV;
        }
    }
    if attach {
        // The grant refuses a role that is not admitted, as `join` does.
        // One admitted only since has no channel, and is refused as `join`
        // refused it.
        match join(links, server, role, &hello) {
            Ok(joined) => place = Some(joined),
            Err(error) => setup_error = error,
        }
    } else if server.admitted(role) && rdma && query {
        if crate::inventory::route_off(&hello.server_gid()) {
            // The user turned this port off for folders. The route list
            // names no route on it, and a hello that names one all the same
            // gets no queue pair: no link, and no route proof. It is
            // refused before the registry retires anything for it.
            setup_error = libc::ENODEV;
        } else if linking && hello.valid(&server.share) {
            // The registry decides before a queue pair exists. It refuses
            // the hello while this process's own to that peer is in flight
            // from the lower GID. Otherwise the peer has no link over this
            // route: what is up here under the key is gone at the peer's
            // end, and retires before the new queue pair is created.
            match key(server, role, &hello).map(|key| links.answer(key)) {
                Some(Ok(taken)) => answering = Some(taken),
                Some(Err(error)) => setup_error = error,
                // The grant refuses a connection whose entry is gone.
                None => {}
            }
        }
        if setup_error == 0 {
            // Rust retains the unique resource owner, publishes borrowed
            // aliases only, then retires it after CPU exit or hands it to
            // its link.
            resource.setup = (server.io.endpoint)(&hello.server_gid(), !linking);
            if resource.setup.error != 0 {
                setup_error = libc::ENODEV;
            }
        }
    }
    let admission = grant(server, role, &hello, query, tcp, setup_error);
    let (status, writable, id, secret) = match &admission {
        Ok(g) => (0, g.writable, g.id, g.secret),
        Err(e) => (*e, false, [0; 16], [0; 32]),
    };
    // A granted RDMA lane is a channel on a link, and its config names
    // both: the number its link drew, and the link's ID. A link hello's
    // config names the link its proof makes, under an ID drawn here, and no
    // channel, and it names a link's cells, as a lane's does. Every other
    // connection has neither: a TCP session, the metadata sibling, a query
    // and its route proof, and a refusal.
    let (number, link) = match &place {
        _ if admission.is_err() => (0, [0; 16]),
        Some(place) => (place.number, *place.link.id()),
        None if linking => (0, link_id(server)),
        None => (0, [0; 16]),
    };
    let wire = config(
        server,
        &hello,
        status,
        writable,
        tcp,
        query && !linking,
        number,
        &link,
        &id,
        &secret,
    );
    let config_deadline = server.clock() + crate::server::TLControlPhaseTimeoutSeconds as f64;
    // SAFETY: owned fixed response borrowed only until synchronous TLS send returns.
    let sent = unsafe { (server.io.write)(channel.0, wire.as_ptr(), wire.len(), config_deadline) };
    let Ok(grant) = admission else {
        if sent == 0 {
            // SAFETY: owned terminal refusal; cancellation can abort the drain.
            unsafe { (server.io.finish)(channel.0, config_deadline) };
        }
        return;
    };
    if sent != 0 {
        if !query {
            if grant.new {
                server.no_resume(role);
            }
            disconnected(server, role);
        }
        return;
    }
    if query && !rdma {
        let deadline = server.clock() + 2.;
        if routes {
            // SAFETY: initialized full route list, TLS borrows only through return.
            let sent = unsafe {
                (server.io.write)(channel.0, route_list.as_ptr(), route_list.len(), deadline)
            };
            if sent != 0 {
                return;
            }
        }
        // SAFETY: this query owns the channel until its complete final reply
        // reaches the physical sender, or cancellation/deadline aborts it.
        unsafe { (server.io.finish)(channel.0, deadline) };
        return;
    }
    let mut transport = MaybeUninit::<Transport>::uninit();
    // SAFETY: the effect allocates only the channel's projection. Success
    // initializes every field; failure retains nothing and leaves output unread.
    let error = unsafe {
        (server.io.transport)(
            server.native,
            channel.0,
            hello.lane(),
            transport.as_mut_ptr(),
        )
    };
    if error != 0 {
        if !query {
            server.no_resume(role);
            disconnected(server, role);
        }
        return;
    }
    // SAFETY: successful native projection fully initialized the disjoint record.
    resource.transport = Some(unsafe { transport.assume_init() });
    let transport = resource.transport.as_ref().unwrap();
    // An RDMA lane's session reads through a staging of its own.
    let staging = if lane {
        let Some(staging) = Staging::new() else {
            server.no_resume(role);
            disconnected(server, role);
            return;
        };
        Some(staging)
    } else {
        None
    };
    // The fence of a queue pair the connection created, for every post on
    // it, and its link watch, which sets the fence once the queue pair's
    // device loses its peer. A link hello's go to the link with the queue
    // pair; any other query's stay until the connection ends.
    let mut _watched = None;
    // The link a link hello made.
    let mut made = None;
    if rdma {
        let deadline = server.clock()
            + if query {
                2.
            } else {
                crate::server::TLControlPhaseTimeoutSeconds as f64
            };
        let mut proof = [0; 80];
        let mut result = if attach {
            // The link was proved when it was made: its channel is open,
            // and Accepted says so.
            attached(&hello, &mut proof);
            Ok(())
        } else {
            let fence = Arc::new(Fence::new());
            let watch = (!resource.setup.name.is_null()).then(|| {
                // SAFETY: the name lives as long as the owner's device list.
                let device = unsafe { CStr::from_ptr(resource.setup.name) };
                link_watch::watch(device.to_bytes(), &fence)
            });
            // The proof's receive and send completed, so the queue pair has
            // no posted work when the proof is accepted.
            let mut proved = prove(
                server,
                role,
                channel,
                &hello,
                &resource.setup,
                &fence,
                deadline,
                &mut proof,
            );
            if proved.is_ok() && linking {
                proved = match &answering {
                    Some(answering) => {
                        let setup = mem::take(&mut resource.setup);
                        // The port may have gone off since the hello was
                        // admitted: the link is seen here or in the list
                        // of those that retire with the port.
                        answering.adopt(link, setup, fence, watch).and_then(|link| {
                            if link.off() {
                                link.retire(libc::ENETDOWN);
                                return Err(libc::ENODEV);
                            }
                            Ok(link)
                        })
                    }
                    // A connection whose entry was gone took no place in
                    // the registry: the queue pair stays the connection's,
                    // which destroys it.
                    None => Err(libc::EACCES),
                }
                .map(|link| made = Some(link));
            } else {
                _watched = Some((fence, watch));
            }
            proved
        };
        if result.is_ok() {
            result = accept_proof(
                server,
                role,
                channel,
                hello.striped(),
                !query,
                writable,
                &mut proof,
                deadline,
            );
        }
        for byte in &mut proof {
            // SAFETY: exclusively owned stack proof; erase transient nonce observably.
            unsafe { ptr::write_volatile(byte, 0) };
        }
        if let Err(error) = result {
            // A link whose Accepted was not written has no other end.
            if let Some(link) = made {
                link.retire(error);
            }
            if !query {
                server.no_resume(role);
                disconnected(server, role);
            }
            return;
        }
        if query {
            if linking {
                // The link is up at this end, and the peer adopts its own
                // once it has read Accepted, then closes this channel. The
                // connection keeps its place in the registry until then,
                // or the phase's deadline: a folder this process mounts
                // takes the link only once that place is given up, and its
                // attaching hello then finds the peer's end adopted. The
                // peer sends nothing more, so the read ends with the
                // channel's end.
                let mut closed = 0u8;
                // SAFETY: the connection's live channel and one writable
                // byte, borrowed until the read returns.
                unsafe { (server.io.read)(channel.0, &mut closed, 1, deadline) };
            }
            // SAFETY: successful Accepted proof is this query's terminal reply.
            // Finish shares the proof's original absolute phase deadline.
            unsafe { (server.io.finish)(channel.0, deadline) };
            return;
        }
    }
    let filesystem = grant.filesystem.as_ref().unwrap();
    let lane = place.zip(staging);
    session(
        server, role, channel, &hello, filesystem, transport, lane, writable,
    );
}
/// Serves a connection's session from the moment its client may send
/// requests until it ends: an RDMA lane's on its place on its link, with
/// its staging, and a TCP session's or the metadata sibling's on the
/// channel alone. The lane's channel is detached when its loop has
/// returned, whatever ended the session, and the link is left as it is.
#[allow(clippy::too_many_arguments)]
fn session(
    server: &Server,
    role: Role,
    channel: Channel,
    hello: &Hello,
    filesystem: &filesystem::Session,
    transport: &Transport,
    lane: Option<(Place, Staging)>,
    writable: bool,
) {
    let tcp = hello.flags() as u64 & protocol::TLShareFlagBulkTCP as u64 != 0;
    if tcp {
        server.observe(role, true, writable, true, channel);
    }
    let lanes = if hello.striped() { hello.lanes() } else { 0 };
    // The staging goes after the place, whose drop detaches the channel.
    let (staging, mut place) = match lane {
        Some((place, staging)) => (Some(staging), Some(place)),
        None => (None, None),
    };
    // An RDMA lane's reads take its staging and its link's slots; a session
    // over TCP has neither.
    let read = match (&place, &staging) {
        (Some(place), Some(staging)) => Some(read_context(
            &place.link,
            staging,
            transport,
            lanes,
            hello.lane(),
        )),
        _ => None,
    };
    let context = server_operations::Context {
        native: transport.native,
        io: transport.operations,
        read: read.as_ref().map_or(ptr::null(), ptr::from_ref),
        timeout: crate::server::TLControlPhaseTimeoutSeconds as f64,
        writable,
        bulk_tcp: tcp,
        auxiliary: matches!(role, Role::Lane(..)),
        lanes,
        lane: hello.lane(),
        write_lanes: if hello.write_lane() { hello.lanes() } else { 0 },
        channel: place.as_ref().map_or(0, |place| place.number),
    };
    let seated = place.as_mut().and_then(Place::seated);
    // SAFETY: the transport, the staging and the filesystem remain retained
    // until operation completion, and the session's channel stays attached
    // until `place` drops, after the loop. All core dispatch is direct
    // Rust-to-Rust.
    unsafe { server_operations::run(&context, filesystem, server, role, seated) };
    disconnected(server, role);
    server.observe(role, false, writable, tcp, channel);
}
/// The route exchange and the proof of the queue pair `setup` holds, which
/// the connection created and nothing else uses, behind `fence`: the
/// challenge the client answers is left in `proof`. The server's admission
/// is checked while each completion is awaited.
#[allow(clippy::too_many_arguments)]
fn prove(
    server: &Server,
    role: Role,
    channel: Channel,
    hello: &Hello,
    setup: &endpoint::Setup,
    fence: &Fence,
    deadline: f64,
    proof: &mut [u8; 80],
) -> Result<(), c_int> {
    let io = server_route::Io {
        read: server.io.read,
        write: server.io.write,
        check: server.io.check,
    };
    let admitted = || {
        if server.admitted(role) {
            0
        } else {
            libc::EACCES
        }
    };
    // SAFETY: the connection's live resources, which it alone posts on and
    // polls until the proof returns, the live channel, and the fence, which
    // outlives the step.
    unsafe {
        server_route::over(
            channel.0,
            &io,
            &setup.created.view,
            fence,
            &setup.peer,
            &hello.0,
            deadline,
            Some(&admitted),
            |route| route.exchange(true).and_then(|_| route.prove(true, proof)),
        )
    }
}
/// The record a connection answers an attaching hello with once its channel
/// is open: a proof's, for the hello's two GIDs, with no nonce, since no
/// queue pair was proved. accept_proof makes it Accepted.
fn attached(hello: &Hello, proof: &mut [u8; 80]) {
    proof.fill(0);
    put_u32(proof, 0, protocol::TLShareRDMAProofMagic as u32);
    put_u32(proof, 4, protocol::TLShareRDMAProofVersion as u32);
    proof[48..64].copy_from_slice(&hello.client_gid());
    proof[64..80].copy_from_slice(&hello.server_gid());
}

#[allow(clippy::too_many_arguments)]
pub(super) fn accept_proof(
    server: &Server,
    role: Role,
    channel: Channel,
    striped: bool,
    publish: bool,
    writable: bool,
    proof: &mut [u8; 80],
    deadline: f64,
) -> Result<(), c_int> {
    if !server.admitted(role) {
        return Err(libc::EACCES);
    }
    if striped && publish {
        server.observe(role, true, writable, false, channel);
    }
    put_u32(proof, 8, protocol::TLShareRDMAProofAccepted as u32);
    // SAFETY: fixed proof borrowed until TLS send returns; registry lock is not held.
    let error = unsafe { (server.io.write)(channel.0, proof.as_ptr(), proof.len(), deadline) };
    if error != 0 {
        if striped && publish {
            server.observe(role, false, writable, false, channel);
        }
        Err(error)
    } else {
        if !striped && publish {
            server.observe(role, true, writable, false, channel);
        }
        Ok(())
    }
}

#[cfg(test)]
#[path = "connection_tests.rs"]
mod tests;
