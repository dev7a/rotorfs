use super::{
    owner::{Identity, Role, Server, credentials_equal},
    platform::{Channel, Transport},
};
use crate::{
    big_endian::put_u32,
    endpoint,
    fence::Fence,
    filesystem, protocol,
    queue::{self, Queue, Stop},
    read, resources, server_operations,
    server_protocol::Hello,
    server_route, server_uplink, verbs, write,
};
use std::{
    ffi::{CStr, c_int},
    mem::MaybeUninit,
    os::fd::AsRawFd,
    ptr,
    sync::Arc,
};
struct Resources<'a> {
    server: &'a Server,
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
#[allow(clippy::too_many_arguments)]
fn config(
    server: &Server,
    hello: &Hello,
    status: c_int,
    writable: bool,
    tcp: bool,
    query: bool,
    id: &[u8; 16],
    secret: &[u8; 32],
) -> [u8; size_of::<protocol::TLShareConfigWire>()] {
    let mut wire = [0; size_of::<protocol::TLShareConfigWire>()];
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
        (16, protocol::TLShareSlotBytes as u64),
        (20, protocol::TLShareDepth as u64),
        (24, protocol::TLShareMaximumRetries as u64),
        (28, protocol::TLShareAckEveryBatches as u64),
        (32, server.name.len() as u64),
        (
            116,
            if query {
                0
            } else if tcp {
                protocol::TLShareTransportTCP as u64
            } else {
                protocol::TLShareTransportRDMA as u64
            },
        ),
    ] {
        put_u32(&mut wire, at, value as u32);
    }
    // totalBytes and freeBytes, 36..52, stay zero in every reply; no client
    // reads them. The share's size and free space go out only in the STAT_FS
    // reply to the trusted Mac's statfs request.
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
        Role::Primary(r) | Role::Lane(r, _) | Role::Metadata(r) => r,
    };
    let e = state.resolve_mut(r).ok_or(libc::EACCES)?;
    let admitted = match role {
        Role::Primary(_) => e.admitted(r),
        Role::Lane(_, i) => Server::lane_authorized(e, r, i),
        Role::Metadata(_) => Server::metadata_authorized(e, r),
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
    let flags = hello.flags() as u64;
    let tcp = flags & protocol::TLShareFlagBulkTCP as u64 != 0;
    let query = flags & protocol::TLShareFlagAccessQuery as u64 != 0;
    let routes = query && flags & protocol::TLShareFlagRouteList as u64 != 0;
    let rdma = !tcp && (!query || flags & protocol::TLShareFlagRequireRDMA as u64 != 0);
    let mut resource = Resources {
        server,
        setup: endpoint::Setup::default(),
        transport: None,
    };
    let mut route_list = [0; size_of::<protocol::TLShareRDMARouteListWire>()];
    let mut setup_error = 0;
    if server.admitted(role) && routes {
        // SAFETY: the live channel the query arrived on, and one complete
        // fixed route-list record the inventory initializes.
        if unsafe { (server.io.routes)(channel.0, route_list.as_mut_ptr()) } != 0 {
            setup_error = libc::ENODEV;
        }
    }
    if server.admitted(role) && rdma {
        // Rust retains the unique resource owner, publishes borrowed aliases
        // only, then retires it after CPU exit.
        resource.setup = endpoint::create_server(&hello.server_gid(), query);
        if resource.setup.error != 0 {
            setup_error = libc::ENODEV;
        }
    }
    let admission = grant(server, role, &hello, query, tcp, setup_error);
    let (status, writable, id, secret) = match &admission {
        Ok(g) => (0, g.writable, g.id, g.secret),
        Err(e) => (*e, false, [0; 16], [0; 32]),
    };
    let wire = config(server, &hello, status, writable, tcp, query, &id, &secret);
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
    let view = resource.setup.created.view;
    let lanes = if hello.striped() { hello.lanes() } else { 0 };
    // The lane's fence, for every post on its queue pair through the
    // connection's end; it lives as long as the contexts. The link watcher
    // sets it too, once the queue pair's device loses its peer, until the
    // connection ends.
    let fence = Arc::new(Fence::new());
    let _link = (rdma && !resource.setup.name.is_null()).then(|| {
        // SAFETY: the name lives as long as the owner's device list.
        let device = unsafe { CStr::from_ptr(resource.setup.name) };
        crate::link_watch::watch(device.to_bytes(), &fence)
    });
    // SAFETY: the connection's live resources, or none, the projection's
    // live operation table and stop flag, and the fence above.
    let lane = unsafe { LaneContexts::new(&view, transport, &*fence, lanes, hello.lane()) };
    let verbs = lane.verbs();
    if rdma {
        let io = server_route::Io {
            read: server.io.read,
            write: server.io.write,
            check: server.io.check,
        };
        let context = server_route::Context {
            native: channel.0,
            qp: view.qp,
            verbs: &verbs,
            local: resource.setup.peer,
        };
        let admitted = || {
            if server.admitted(role) {
                0
            } else {
                libc::EACCES
            }
        };
        let route = server_route::Route {
            c: &context,
            io: &io,
            hello: &hello.0,
            deadline: server.clock()
                + if query {
                    2.
                } else {
                    crate::server::TLControlPhaseTimeoutSeconds as f64
                },
            admission: Some(&admitted),
        };
        let mut proof = [0; 80];
        let mut result = route
            .exchange(true)
            .and_then(|_| route.prove(true, &mut proof));
        if result.is_ok() && !query {
            // The proof's receive and send completed, so U becomes the only
            // posted receive. The client sends no uplink frame before it
            // reads Accepted, which follows.
            // SAFETY: the connection owns the QP and retains the registered
            // slab through outstanding DMA and retirement.
            result = unsafe { server_uplink::post(&verbs) };
        }
        if result.is_ok() {
            result = accept_proof(
                server,
                role,
                channel,
                hello.striped(),
                !query,
                writable,
                &mut proof,
                route.deadline,
            );
        }
        for byte in &mut proof {
            // SAFETY: exclusively owned stack proof; erase transient nonce observably.
            unsafe { ptr::write_volatile(byte, 0) };
        }
        if result.is_err() {
            if !query {
                server.no_resume(role);
                disconnected(server, role);
            }
            return;
        }
        if query {
            // SAFETY: successful Accepted proof is this query's terminal reply.
            // Finish shares the proof's original absolute phase deadline.
            unsafe { (server.io.finish)(channel.0, route.deadline) };
            return;
        }
    }
    if tcp {
        server.observe(role, true, writable, true, channel);
    }
    let filesystem = grant.filesystem.as_ref().unwrap();
    let context = server_operations::Context {
        native: transport.native,
        io: transport.operations,
        read: &lane.read,
        write: &lane.write,
        verbs: &verbs,
        timeout: crate::server::TLControlPhaseTimeoutSeconds as f64,
        writable,
        bulk_tcp: tcp,
        auxiliary: matches!(role, Role::Lane(..)),
        lanes,
        lane: hello.lane(),
    };
    // SAFETY: owned transport/resources and filesystem Arc remain retained until
    // operation completion. All core dispatch is direct Rust-to-Rust.
    unsafe { server_operations::run(&context, filesystem, server, role) };
    disconnected(server, role);
    server.observe(role, false, writable, tcp, channel);
}

/// The contexts of a connection's lane, whose queue pair Rust posts and
/// polls itself: the queue of its resources' view (its uplink and route
/// proof, read SENDs and write receives; a TCP session's view has none), and
/// the read and write contexts over it. Their waits end once the
/// projection's stop flag is set, and a write's receive wait also once the
/// projection's operation table reports its channel closed. Every one of
/// them posts behind the lane's fence, which each of those ends sets.
pub(super) struct LaneContexts {
    pub(super) queue: Queue,
    pub(super) read: read::ReadContext,
    pub(super) write: write::WriteContext,
}
impl LaneContexts {
    /// # Safety
    /// The view's memory region is null or live, the projection's operation
    /// table is live, and its stop flag is null or stays live, as `fence`
    /// does, while the contexts are used.
    pub(super) unsafe fn new(
        view: &resources::Resources,
        transport: &Transport,
        fence: *const Fence,
        lanes: u32,
        lane: u32,
    ) -> Self {
        // SAFETY: the caller's live memory region, or none, and live fence.
        let queue = unsafe { Queue::new(view, protocol::TLShareSlotBytes as u32, fence) };
        let stop = Stop {
            own: transport.stop,
            process: ptr::null(),
        };
        Self {
            queue,
            read: read::ReadContext {
                queue,
                stop,
                slab: view.slab.cast(),
                slab_bytes: view.slab_bytes,
                staging: view.staging.cast(),
                staging_bytes: view.staging_bytes,
                message_bytes: protocol::TLShareSlotBytes as u32,
                depth: protocol::TLShareDepth as u32,
                lanes,
                lane,
            },
            write: write::WriteContext {
                queue,
                stop,
                channel: transport.native,
                // SAFETY: the caller's live operation table.
                closed: unsafe { (*transport.operations).closed },
                slab: view.slab.cast(),
                slab_bytes: view.slab_bytes,
                message_bytes: protocol::TLShareSlotBytes as u32,
                depth: protocol::TLShareDepth as u32,
                timeout_seconds: queue::COMPLETION_TIMEOUT,
            },
        }
    }
    /// The verbs context of the lane's uplink, route proof and frames, which
    /// posts on this lane's queue: the lane stays in place while it is used.
    pub(super) fn verbs(&self) -> verbs::Context {
        verbs::Context {
            native: ptr::from_ref(&self.queue).cast_mut().cast(),
            send: self.queue.send.cast(),
            receive: self.queue.receive.cast(),
            slab: self.queue.slab,
            data: self.queue.data_bytes,
            slab_bytes: self.queue.slab_bytes,
            slot: protocol::TLShareSlotBytes as u32,
            depth: protocol::TLShareDepth as u32,
            stop: ptr::null(),
            control: ptr::null(),
            fence: self.queue.fence,
            posts: std::ptr::null(),
        }
    }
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
