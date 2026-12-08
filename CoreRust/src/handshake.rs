//! Client authentication, fixed-transport handshake, lane admission and the
//! metadata sibling. The reader's identity, the control socket, its watch
//! and the broker requests are the core's own; native keeps the RDMA route
//! and builds lane readers (RotorFSReaderNativeIO). Every entry here runs
//! under the reader's monitor, and no mutable Rust state reference spans a
//! callback or teardown.
//!
//! An RDMA lane attaches to the link the Agent made, which its credential
//! names with the region the lane shares with the Agent. The handshake maps
//! the region before it sends its hello, which carries Attach and the
//! link's ID. The config must name that link, and any channel. The lane
//! creates no queue pair and proves no route: the server answers Accepted
//! at once, with no nonce. The Agent, whose relay the config passes, binds
//! the lane's channel to the region before it lets Accepted through. With
//! Accepted's first byte the relay passes the slab of the lane's link, the
//! end of the Agent's pipe that the lane keeps while it maps that slab, and
//! the folder's bell; the lane's port takes them (cells/port.rs). A write
//! lane's relay passes the bell alone. The handshake ends once the region
//! reads attached, which it waits for until `verbs::TIMEOUT` seconds after
//! its hello. A credential for an RDMA lane that names no region is refused
//! with EPROTO before anything is sent.
//!
//! The Agent watches the lane's link, and the lane learns from its region
//! that it lost its transport. Which link's peer went, and when, each
//! process notes for itself: an attaching lane's handshake starts the link
//! watcher of this process (link_watch.rs) before it maps its region, so a
//! session over more than one link can tell a pulled cable, with another
//! left to carry the folder, from any other failure (Reader::lane_lost).
use crate::{
    big_endian::{put_u32, u32_at},
    broker::{self, Credential},
    cells::port::Port,
    file_state::Object,
    protocol,
    reader::{Bytes, Config, Failure, Lane, NativeFailure, Reader, Route, Shared, Text, export},
};
use std::{
    ffi::{CStr, c_int},
    os::fd::{IntoRawFd, OwnedFd},
    ptr,
};
/// What a handshake asks the server for: the share and trust it names, the
/// route, a lane's parent session, and the access and transport.
#[derive(Clone, Copy)]
pub(crate) struct Input {
    pub(crate) trust: [u8; 16],
    pub(crate) share: [u8; 16],
    pub(crate) client: Bytes,
    pub(crate) server: Bytes,
    pub(crate) parent_id: Bytes,
    pub(crate) parent_secret: Bytes,
    /// The region an RDMA lane shares with the Agent, as its credential
    /// named it, with the Agent's link the lane attaches to.
    pub(crate) region: Shared,
    pub(crate) count: u32,
    pub(crate) index: u32,
    pub(crate) trust_present: bool,
    pub(crate) share_present: bool,
    pub(crate) device_present: bool,
    pub(crate) tcp: bool,
    pub(crate) write: bool,
    /// The lane is a write lane of its parent session: `count` counts the
    /// session's write lanes, from 1, and `index` is its number among them.
    pub(crate) write_lane: bool,
}
fn equal(left: &[u8], right: &[u8]) -> bool {
    left.len() == right.len()
        && left
            .iter()
            .zip(right)
            .fold(0, |difference, (a, b)| difference | (a ^ b))
            == 0
}
/// Whether `accepted` is the record a server answers an attaching hello
/// with once the lane's channel is open on its link: a proof's Accepted for
/// the route between `client` and `server`, with no nonce, since no queue
/// pair was proved (server/connection.rs, `attached`). `protocol::rdma_proof`
/// takes only a record with a nonce, which a proved queue pair's has.
fn attach_accepted(accepted: &[u8; 80], client: &[u8], server: &[u8]) -> bool {
    u32_at(accepted, 0) as u64 == protocol::TLShareRDMAProofMagic as u64
        && u32_at(accepted, 4) as u64 == protocol::TLShareRDMAProofVersion as u64
        && u32_at(accepted, 8) as u64 == protocol::TLShareRDMAProofAccepted as u64
        && u32_at(accepted, 12) == 0
        && accepted[16..48].iter().all(|&b| b == 0)
        && protocol::gid_valid(client)
        && protocol::gid_valid(server)
        && equal(&accepted[48..64], client)
        && equal(&accepted[64..80], server)
}
/// Whether a config's `channel` and `link` are those of a session over TCP,
/// which has neither, or of an RDMA lane that attaches to the link `named`:
/// a channel number, whatever it is, and that link's ID.
fn placed(channel: u32, link: &[u8; 16], named: Option<&[u8; 16]>) -> bool {
    match named {
        None => channel == 0 && *link == [0; 16],
        Some(named) => channel != 0 && *link != [0; 16] && equal(link, named),
    }
}
// A region's name fits a credential's field for it with its terminator.
const _: () = assert!(
    crate::region::TLRegionNameBytes as usize + 1
        == broker::TLConnectionBrokerRegionNameBytes as usize
);
/// The region `region` names, mapped: the port of a lane that attaches.
fn map(region: &Shared) -> Result<Port, Failure> {
    let failed = |code| Failure::new(c"shared lane region is unavailable", code);
    let name = CStr::from_bytes_until_nul(&region.name).map_err(|_| failed(libc::EINVAL))?;
    let bytes = usize::try_from(region.bytes).map_err(|_| failed(libc::EINVAL))?;
    Port::map(name, bytes).map_err(failed)
}
struct Handshake<'a> {
    reader: &'a Reader,
    input: Input,
}
impl Handshake<'_> {
    /// Reads all of `bytes` from the control socket, untimed, as `transfer`
    /// does, and keeps the descriptor that came with the first of them, if
    /// one did: whether the read succeeded, and that descriptor.
    fn receive_rights(&self, bytes: &mut [u8]) -> (bool, Vec<OwnedFd>) {
        // SAFETY: the reader's control, which the monitor keeps for the
        // whole of the synchronous read, or none.
        match unsafe { self.reader.client().control.as_ref() } {
            Some(control) => {
                let (code, rights) = control.receive_rights(bytes, None);
                (code == 0, rights)
            }
            None => (false, Vec::new()),
        }
    }
    fn transfer(&self, bytes: &mut [u8], writing: bool, deadline: Option<f64>) -> bool {
        // SAFETY: an initialized local record retained throughout the
        // synchronous transfer, exclusively borrowed for a read.
        unsafe {
            self.reader
                .client()
                .control
                .as_ref()
                .is_some_and(|control| {
                    control.transfer(bytes.as_mut_ptr(), bytes.len(), writing, deadline) == 0
                })
        }
    }
    fn establish(&self, descriptor: c_int) -> Result<(), Failure> {
        let reader = self.reader;
        // SAFETY: the idle reader adopts the consumed descriptor before the
        // handshake validates anything; the monitor is held.
        let control = unsafe {
            crate::reader::reader_open_control(ptr::from_ref(reader).cast_mut(), descriptor)
        };
        if control.is_null() {
            return Err(Failure::new(c"invalid local control relay", libc::EINVAL));
        }
        let i = &self.input;
        if !i.trust_present
            || !i.share_present
            || i.count == 0
            || i.count as u64 > protocol::TLShareMaximumReadLanes as u64
            || i.index >= i.count
            || (i.count > 1 && i.tcp)
            // A lane that joins a session carries its ID and secret: every
            // read lane but the first, and every write lane, which writes
            // and runs over RDMA.
            || ((i.index > 0 || i.write_lane)
                && (i.parent_id.length != 16 || i.parent_secret.length != 32))
            || (i.write_lane && (i.tcp || !i.write))
        {
            return Err(Failure::new(
                c"invalid trust or share identity",
                libc::EINVAL,
            ));
        }
        let valid_gids = i.client.length == 16
            && i.server.length == 16
            && protocol::gid_valid(&i.client.bytes[..16])
            && protocol::gid_valid(&i.server.bytes[..16]);
        if (i.tcp && (i.client.present || i.server.present || i.device_present))
            || (!i.tcp && (!valid_gids || !i.device_present))
        {
            return Err(Failure::new(c"invalid selected RDMA route", libc::EPROTO));
        }
        // An RDMA lane attaches to the Agent's link, which its credential
        // names with the region the two share: a credential that names
        // none is refused. The lane maps the region before its hello, since
        // the Agent unlinks the region's name once the server's config
        // binds the lane's channel.
        let attaching = !i.tcp;
        let port = if attaching {
            if !i.region.present() || i.region.link == [0; 16] {
                return Err(Failure::new(c"invalid shared lane region", libc::EPROTO));
            }
            // The lane's link and its queue pair are the Agent's, and the
            // Agent's link watcher is in the Agent's process. This process
            // notes for itself which link's peer goes, and when, from the
            // lane's first step on: a session over more than one link asks
            // for it once it failed (Reader::lane_lost).
            crate::link_watch::start();
            Some(map(&i.region)?)
        } else {
            None
        };
        // An attaching lane waits until then for the Agent to bind its
        // channel: a time from its hello.
        let attach_deadline = crate::control::monotonic() + crate::verbs::TIMEOUT;
        let mut hello = [0; size_of::<protocol::TLShareHelloWire>()];
        put_u32(&mut hello, 0, protocol::TLShareHelloMagic as u32);
        put_u32(&mut hello, 4, protocol::TLShareProtocolVersion as u32);
        let flags = if i.write {
            protocol::TLShareFlagReadWrite as u64
        } else {
            0
        } | if i.tcp {
            protocol::TLShareFlagBulkTCP as u64
        } else {
            0
        } | if i.write_lane {
            protocol::TLShareFlagWriteLane as u64
        } else if i.count > 1 {
            protocol::TLShareFlagStripedRead as u64
        } else {
            0
        } | if attaching {
            protocol::TLShareFlagAttach as u64
        } else {
            0
        };
        put_u32(&mut hello, 8, flags as u32);
        // A session's read lanes are counted from two, and its write lanes
        // from one.
        put_u32(
            &mut hello,
            12,
            if i.count > 1 || i.write_lane {
                (i.count << 16) | i.index
            } else {
                0
            },
        );
        hello[16..32].copy_from_slice(&i.share);
        hello[32..48].copy_from_slice(&i.trust);
        if i.index > 0 || i.write_lane {
            hello[48..64].copy_from_slice(&i.parent_id.bytes[..16]);
            hello[64..96].copy_from_slice(&i.parent_secret.bytes);
        }
        if !i.tcp {
            hello[96..112].copy_from_slice(&i.client.bytes[..16]);
            hello[112..128].copy_from_slice(&i.server.bytes[..16]);
        }
        if attaching {
            // The link the lane attaches to, which only an attaching hello
            // names.
            hello[128..144].copy_from_slice(&i.region.link);
        }
        let mut config = [0; size_of::<protocol::TLShareConfigWire>()];
        if !self.transfer(&mut hello, true, None)
            || !self.transfer(&mut config, false, None)
            || u32_at(&config, 0) as u64 != protocol::TLShareConfigMagic as u64
            || u32_at(&config, 4) as u64 != protocol::TLShareProtocolVersion as u64
        {
            return Err(Failure::new(
                c"invalid share-server handshake",
                libc::EPROTO,
            ));
        }
        let (status, name_length) = (u32_at(&config, 8), u32_at(&config, 32) as usize);
        let (slot, depth, retries, ack) = (
            u32_at(&config, 16),
            u32_at(&config, 20),
            u32_at(&config, 24),
            u32_at(&config, 28),
        );
        let transport = u32_at(&config, 116) as u64;
        let channel = u32_at(&config, 120);
        let link: [u8; 16] = config[36..52].try_into().unwrap();
        // SAFETY: owned scalar fields under the reader monitor. Preserve
        // publication order on rejected configurations as well as successful
        // initialization.
        unsafe {
            let state = &mut *reader.metadata.get();
            state.slot = slot;
            state.depth = depth;
            state.retries = retries;
        };
        // An RDMA lane's messages are cells of one length, and each end
        // keeps a fixed number of receives posted for them; a TCP session's
        // config names the frames TCP carries.
        let (cell, receives) = if i.tcp {
            (
                protocol::TLShareSlotBytes as u64,
                protocol::TLShareDepth as u64,
            )
        } else {
            (
                protocol::TLShareCellBytes as u64,
                protocol::TLShareCellReceiveDepth as u64,
            )
        };
        if status != 0
            || name_length == 0
            || name_length > 64
            || slot as u64 != cell
            || depth as u64 != receives
            || retries == 0
            || retries as u64 > protocol::TLShareMaximumRetries as u64
            || ack as u64 != protocol::TLShareAckEveryBatches as u64
            || !equal(&config[124..140], &i.share)
            || !equal(&config[140..156], &i.trust)
            // An RDMA lane is on the link its credential named, on
            // whichever channel the server drew, and a TCP session has
            // neither.
            || !placed(channel, &link, attaching.then_some(&i.region.link))
            || transport
                != if i.tcp {
                    protocol::TLShareTransportTCP as u64
                } else {
                    protocol::TLShareTransportRDMA as u64
                }
        {
            return Err(if status == 0 {
                Failure::new(c"unsafe share-server configuration", libc::EPROTO)
            } else {
                Failure::new(c"share authentication failed", status as c_int)
            });
        }
        // The share's name is its server's UTF-8, with every character the
        // bytes carry, a leading byte-order mark included.
        let name = &config[52..52 + name_length];
        if std::str::from_utf8(name).is_err() {
            return Err(Failure::new(c"invalid share name encoding", libc::EPROTO));
        }
        reader.set_share_name(name);
        let writable = u32_at(&config, 12) as u64 & protocol::TLShareFlagReadWrite as u64 != 0;
        // SAFETY: synchronous scalar publication under the monitor.
        unsafe {
            (*reader.metadata.get())
                .writable
                .store(writable, std::sync::atomic::Ordering::Relaxed)
        };
        if (i.count > 1 || i.write_lane)
            && (writable != i.write
                || config[156..172].iter().all(|b| *b == 0)
                || config[172..204].iter().all(|b| *b == 0))
        {
            return Err(if i.write && !writable {
                Failure::new(c"share did not grant write access", libc::EROFS)
            } else {
                Failure::new(c"unsafe striped read grant", libc::EPROTO)
            });
        }
        // SAFETY: fixed ID and secret arrays under the monitor.
        unsafe {
            let state = &mut *reader.metadata.get();
            state.session_id.copy_from_slice(&config[156..172]);
            state.session_secret.copy_from_slice(&config[172..204]);
            state.tcp = transport == protocol::TLShareTransportTCP as u64;
        };
        reader.session().record_generation(1);
        if i.write && !writable {
            return Err(Failure::new(
                c"share did not grant write access",
                libc::EROFS,
            ));
        }
        if transport == protocol::TLShareTransportTCP as u64 {
            reader.set_device_name(b"authenticated_tcp");
            return Ok(());
        }
        match port {
            Some(port) => self.attach(port, channel, attach_deadline),
            // A config that passed for a lane with no region is a TCP
            // session's, which returned above.
            None => Err(Failure::new(
                c"unsafe share-server configuration",
                libc::EPROTO,
            )),
        }
    }
    /// The rest of an RDMA lane's handshake, once its config passed and
    /// named `channel` on the Agent's link: the server's Accepted, then the
    /// wait, until `deadline`, for the Agent to bind the lane's channel to
    /// the region `port` maps. The lane has no queue pair: nothing is
    /// created, watched, exchanged or proved, and its device is the one its
    /// route names, which the Agent's link is on.
    fn attach(&self, mut port: Port, channel: u32, deadline: f64) -> Result<(), Failure> {
        let (reader, i) = (self.reader, &self.input);
        reader.set_device_name(reader.route().device.value());
        let unattached = |code| Failure::new(c"shared lane region was not attached", code);
        // Accepted follows the config with nothing asked in between, so it
        // waits as the config did. The Agent's relay passes the slab of
        // the lane's link, the end of the pipe the lane keeps while it maps
        // that slab, and then the folder's bell, with its first byte
        // (relay.rs). A write lane reads no cell in the slab: its relay
        // passes the bell alone.
        let mut accepted = [0; 80];
        let (read, rights) = self.receive_rights(&mut accepted);
        let mut rights = rights.into_iter();
        let (slab, held) = if i.write_lane {
            (None, None)
        } else {
            (rights.next(), rights.next())
        };
        let bell = rights.next();
        if !read || !attach_accepted(&accepted, &i.client.bytes[..16], &i.server.bytes[..16]) {
            // An Agent that could bind no channel lets no Accepted through
            // and ends the channel: the region then says why. A region
            // that is still pending, or attached, says nothing.
            return Err(match port.attached(crate::control::monotonic()) {
                Err(code) if code != libc::ETIMEDOUT => unattached(code),
                _ => Failure::new(c"share lane attachment was not accepted", libc::EPROTO),
            });
        }
        // The Agent bound the channel before it let Accepted through, so
        // the region reads attached already unless the lane's relay is not
        // the Agent's own. A region the Agent failed or let go carries its
        // errno.
        port.attached(deadline).map_err(unattached)?;
        // The Agent takes the channel's number from the config as it passes
        // its relay: the same bytes this handshake read.
        if port.channel() != channel {
            return Err(Failure::new(
                c"shared lane region is bound to another channel",
                libc::EPROTO,
            ));
        }
        // The lane reads the cells of its reads in the link's slab, which
        // the port maps from the descriptor the relay passed. A lane whose
        // relay passed none has nowhere to read them. A write lane reads
        // none, and maps no slab.
        let unmapped = |code| Failure::new(c"shared lane slab was not mapped", code);
        if !i.write_lane {
            let (Some(slab), Some(held)) = (slab, held) else {
                return Err(unmapped(libc::EPROTO));
            };
            port.take_slab(slab, held).map_err(unmapped)?;
        }
        // The port says at once that it holds the bell, and rings it from
        // its first request on. A lane whose relay passed none pushes all
        // the same.
        if let Some(bell) = bell {
            port.take_bell(bell);
        }
        // The region's slab is the lane's from here: the cache's pool over
        // it starts full, and the lane's first request rings the doorbell.
        // SAFETY: the monitor is held, and no job or copy runs before the
        // handshake returns.
        unsafe { reader.start_port(port) };
        Ok(())
    }
}
/// Whether a lane `credential` is one a primary serving `share` over `route`
/// with `writable` access can admit beside the lanes it `admitted`: a read
/// lane of its own share with its access, and a route no other member uses.
fn lane_admissible(
    share: &crate::reader::Share,
    route: &Route,
    writable: bool,
    admitted: &[Box<Credential>],
    credential: &Credential,
) -> bool {
    !credential.tcp
        && credential.writable == writable
        && credential.lane_count == 0
        && credential.writer_count == 0
        && share.named_by(credential)
        && !route.overlaps(credential)
        && admitted
            .iter()
            .all(|prior| !Route::of(prior).overlaps(credential))
}
/// Whether a write lane's `credential` is one a primary serving `share` can
/// admit on the link of the read lane whose route is `route`: a lane of its
/// own share that writes, over RDMA, on exactly that route, and on the link
/// that read lane's region names.
fn write_lane_admissible(
    share: &crate::reader::Share,
    route: &Route,
    credential: &Credential,
) -> bool {
    !credential.tcp
        && credential.writable
        && credential.lane_count == 0
        && credential.writer_count == 0
        && share.named_by(credential)
        && route.matches(credential)
        && route.region.link != [0; 16]
        && Route::of(credential).region.link == route.region.link
}
impl Reader {
    fn assert_held(&self) {
        debug_assert!(self.session().held(), "the caller holds the reader monitor");
    }
    /// Authenticates the control channel `descriptor`, which the call
    /// consumes, and for a primary starts its watch.
    pub(crate) unsafe fn connect_locked(
        &self,
        descriptor: c_int,
        input: &Input,
    ) -> Result<(), Failure> {
        self.assert_held();
        Handshake {
            reader: self,
            input: *input,
        }
        .establish(descriptor)?;
        // The session's first read lane watches its control. A write lane's
        // number 0 is no primary's.
        if input.index == 0 && !input.write_lane {
            // SAFETY: the monitor is held; the watch starts only after a
            // successful handshake.
            unsafe { self.start_watch() }.map_err(|(message, code)| Failure::new(message, code))?;
        }
        Ok(())
    }
    /// Admits the read lanes whose broker sockets are `sockets`: asks the
    /// broker for each lane's credential, checks it, and has native connect
    /// a lane reader over it. Publishes the whole family or none of it; a
    /// failure fails the session terminally.
    pub(crate) unsafe fn admit_locked(&self, sockets: &[Vec<u8>]) -> Result<(), Failure> {
        self.assert_held();
        self.set_lane_sockets(sockets);
        // SAFETY: the monitor protects the lane configuration.
        let (count, index, writable) = unsafe {
            let state = &*self.metadata.get();
            (
                state.lanes,
                state.lane,
                state.writable.load(std::sync::atomic::Ordering::Relaxed),
            )
        };
        if sockets.len().checked_add(1) != Some(count as usize)
            || index != 0
            // SAFETY: the monitor protects membership throughout admission.
            || unsafe { self.child_count() } != 0
        {
            return Err(Failure::new(c"invalid read lane assembly", libc::EINVAL));
        }
        let route = self.route();
        let mut admitted = Vec::new();
        let mut children = Vec::new();
        let result = (|| -> Result<(), Failure> {
            for (lane, socket) in sockets.iter().enumerate() {
                let grant = self.credential(Some(socket), writable)?;
                let name = self.share_name();
                let share = crate::reader::Share {
                    name: &name,
                    trust: self.trust(),
                    share: self.share(),
                };
                if !lane_admissible(&share, &route, writable, &admitted, &grant.value) {
                    return Err(Failure::new(
                        c"read lanes do not have distinct, matching credentials",
                        libc::EPROTO,
                    ));
                }
                // SAFETY: the monitor is held, as this admission's caller
                // holds it.
                let (child, credential) =
                    unsafe { self.connect_lane(grant, count, lane as u32 + 1, writable, false) };
                admitted.push(credential);
                children.push(child?);
            }
            Ok(())
        })();
        if let Err(failure) = result {
            for child in &children {
                // SAFETY: each connected child stays owned through invalidation.
                unsafe { &*child.reader }.session().invalidate();
            }
            self.session().terminal_locked();
            return Err(failure);
        }
        let mut links = vec![self.device_name()];
        for child in &children {
            // SAFETY: each connected child stays owned in the list.
            links.push(unsafe { &*child.reader }.device_name());
        }
        self.record_links(links);
        // SAFETY: the monitor is held; ownership moves into the family.
        unsafe { self.publish_children(children) };
        Ok(())
    }
    /// Has native connect a lane reader over `grant`'s control, as lane
    /// `lane` of `lanes`, a write lane's count and number when
    /// `write_lane`, with this session's ID and secret as its parent's: the
    /// lane, or its connect's failure, and the grant's credential, which
    /// the caller keeps while it admits the lanes after it.
    ///
    /// # Safety
    /// The caller holds the reader's monitor.
    unsafe fn connect_lane(
        &self,
        grant: broker::Grant,
        lanes: u32,
        lane: u32,
        writable: bool,
        write_lane: bool,
    ) -> (Result<Lane, Failure>, Box<Credential>) {
        // SAFETY: the monitor protects the session secrets the lane
        // presents to its server.
        let (id, secret) = unsafe {
            let state = &*self.metadata.get();
            (
                Bytes::of(&state.session_id),
                Bytes::of(&state.session_secret),
            )
        };
        let broker = self.broker.as_ref();
        let text = |bytes: Option<&[u8]>| Text {
            bytes: bytes.map_or(ptr::null(), <[u8]>::as_ptr),
            length: bytes.map_or(0, <[u8]>::len),
        };
        let config = Config {
            trust: grant.value.trust,
            share: grant.value.share,
            connection: broker.map_or([0; 16], |broker| broker.connection),
            parent_id: id,
            parent_secret: secret,
            broker_socket: text(broker.and_then(|broker| broker.socket.as_deref())),
            broker_root: text(broker.and_then(|broker| broker.root.as_deref())),
            telemetry: ptr::null(),
            broker_pid: broker.map_or(0, |broker| broker.pid),
            lanes,
            lane,
            trust_present: true,
            share_present: true,
            broker_present: broker.is_some(),
            write: writable,
            tcp: false,
            write_lane,
        };
        let lane_route = Route::of(&grant.value);
        let mut failure = NativeFailure::NONE;
        // SAFETY: the configuration's bytes live through the call; native
        // consumes the descriptor and returns a +1 owner.
        let child = unsafe {
            (self.native_io.child)(
                self.native,
                &config,
                &lane_route,
                grant.control.map_or(-1, IntoRawFd::into_raw_fd),
                &mut failure,
            )
        };
        if child.native.is_null() {
            // SAFETY: a lane reader's failure is one its connect gave, whose
            // text is static.
            return (Err(unsafe { failure.static_failure() }), grant.value);
        }
        assert!(!child.core.is_null(), "a connected lane reader has a core");
        let lane = Lane {
            _native: Object {
                pointer: child.native,
                release: self.native_io.release,
            },
            reader: child.core,
        };
        (Ok(lane), grant.value)
    }
    /// Admits the session's write lanes, whose broker sockets are
    /// `sockets`, one for each read lane, in the read lanes' order: asks
    /// the broker for each lane's credential, checks that it names the
    /// route and the link of the read lane of its number, and has native
    /// connect a lane reader over it. Publishes all of them or none; a
    /// failure fails the session terminally. With no socket the session has
    /// no write lane, as when it runs over TCP, and a reader that does not
    /// write connects none, whatever its credential lists. The read lanes
    /// are admitted first.
    pub(crate) unsafe fn admit_write_lanes_locked(
        &self,
        sockets: &[Vec<u8>],
    ) -> Result<(), Failure> {
        self.assert_held();
        self.set_writer_sockets(sockets);
        // SAFETY: the monitor protects the lane configuration.
        let (count, index, writable, tcp) = unsafe {
            let state = &*self.metadata.get();
            (
                state.lanes,
                state.lane,
                state.writable.load(std::sync::atomic::Ordering::Relaxed),
                state.tcp,
            )
        };
        if sockets.is_empty() || !writable {
            return Ok(());
        }
        // SAFETY: the monitor protects membership throughout admission.
        let family = unsafe { self.family() };
        if sockets.len() != count as usize
            || family.children.len() + 1 != count as usize
            || !family.writers.is_empty()
            || index != 0
            || self.write_lane()
            || tcp
        {
            return Err(Failure::new(c"invalid write lane assembly", libc::EINVAL));
        }
        let mut writers = Vec::new();
        let result = (|| -> Result<(), Failure> {
            for (lane, socket) in sockets.iter().enumerate() {
                let grant = self.credential(Some(socket), true)?;
                let name = self.share_name();
                let share = crate::reader::Share {
                    name: &name,
                    trust: self.trust(),
                    share: self.share(),
                };
                // SAFETY: the snapshot keeps each read lane's reader.
                let route = unsafe { &*family.reader(lane) }.route();
                if !write_lane_admissible(&share, &route, &grant.value) {
                    return Err(Failure::new(
                        c"write lanes are not on their read lanes' links",
                        libc::EPROTO,
                    ));
                }
                // SAFETY: the monitor is held, as this admission's caller
                // holds it.
                let (child, _credential) =
                    unsafe { self.connect_lane(grant, count, lane as u32, true, true) };
                writers.push(child?);
            }
            Ok(())
        })();
        if let Err(failure) = result {
            for child in &writers {
                // SAFETY: each connected child stays owned through invalidation.
                unsafe { &*child.reader }.session().invalidate();
            }
            self.session().terminal_locked();
            return Err(failure);
        }
        // SAFETY: the monitor is held; ownership moves into the family.
        unsafe { self.publish_writers(writers) };
        Ok(())
    }
    /// A credential from the broker socket `socket` for this reader's access.
    fn credential(&self, socket: Option<&[u8]>, writable: bool) -> Result<broker::Grant, Failure> {
        let broker = self
            .broker
            .as_ref()
            .ok_or(Failure::new(c"invalid broker resource", libc::EINVAL))?;
        broker
            .credential(socket, if writable { 2 } else { 1 })
            .map_err(|(code, message)| Failure::new(message, code))
    }
    /// Attaches the metadata sibling whose broker socket is `socket`: none for
    /// authenticated TCP, required for RDMA. A socket that names a data relay
    /// already admitted is refused before the broker is asked, since asking
    /// for it would replace that relay.
    pub(crate) unsafe fn attach_metadata_locked(&self, socket: &[u8]) -> Result<(), Failure> {
        self.assert_held();
        if self.metadata_control.attached() {
            return Err(Failure::new(
                c"metadata sibling is already attached",
                libc::EBUSY,
            ));
        }
        let broker_socket = self
            .broker
            .as_ref()
            .and_then(|broker| broker.socket.as_deref());
        if !socket.is_empty()
            && (broker_socket.is_some_and(|relay| broker::same_socket(socket, relay))
                || self
                    .lane_sockets()
                    .iter()
                    .chain(&self.writer_sockets())
                    .any(|relay| broker::same_socket(socket, relay)))
        {
            return Err(Failure::new(
                c"metadata relay aliases an admitted data relay",
                libc::EPROTO,
            ));
        }
        // SAFETY: the monitor protects the negotiated configuration.
        let (tcp, writable) = unsafe {
            let state = &*self.metadata.get();
            (
                state.tcp,
                state.writable.load(std::sync::atomic::Ordering::Relaxed),
            )
        };
        if tcp {
            if socket.is_empty() {
                return Ok(());
            }
        } else if !socket.is_empty() && broker_socket != Some(socket) {
            let grant = self.credential(Some(socket), writable)?;
            let credential = &grant.value;
            if !credential.tcp
                && credential.writable == writable
                && self.names_share(credential)
                && self.route().matches(credential)
                && credential.lane_count == 0
                && credential.metadata().is_empty()
                // The sibling carries no cells, so it shares no region.
                && !credential.shared()
            {
                let mut input = self.input(writable, false);
                // SAFETY: the monitor protects the session secrets.
                unsafe {
                    let state = &*self.metadata.get();
                    input.parent_id = Bytes::of(&state.session_id);
                    input.parent_secret = Bytes::of(&state.session_secret);
                }
                let descriptor = grant.control.map_or(-1, IntoRawFd::into_raw_fd);
                // SAFETY: the monitor is held, after every data lane; the
                // sibling consumes the descriptor.
                return unsafe { self.connect_metadata_locked(descriptor, &input) };
            }
        }
        Err(Failure::new(
            c"metadata credential does not match the admitted data session",
            libc::EPROTO,
        ))
    }
    /// Authenticates the metadata sibling over `descriptor`, which the call
    /// consumes. The sibling allocates no RDMA reader or cache.
    unsafe fn connect_metadata_locked(
        &self,
        descriptor: c_int,
        input: &Input,
    ) -> Result<(), Failure> {
        let i = *input;
        let channel = &self.metadata_control;
        let _guard = channel.monitor();
        // A successful creation owns the descriptor.
        let control = crate::control::create(descriptor);
        if channel.attached() {
            drop(control);
            return Err(Failure::new(
                c"metadata sibling already attached",
                libc::EBUSY,
            ));
        }
        let mut failure = None;
        let result = (|| -> Result<(), c_int> {
            let control = control.ok_or(libc::EINVAL)?;
            // SAFETY: primary→metadata excludes configuration/binding replacement.
            let state = unsafe { &*self.metadata.get() };
            if channel.attached()
                || state.tcp
                || state.lane != 0
                || self.write_lane()
                || !i.trust_present
                || !i.share_present
                || i.tcp
                || !i.device_present
                || i.index != 0
                || i.count != state.lanes
                || i.write != state.writable.load(std::sync::atomic::Ordering::Relaxed)
                || i.parent_id.length != 16
                || i.parent_secret.length != 32
                || !equal(&i.parent_id.bytes[..16], &state.session_id)
                || !equal(&i.parent_secret.bytes, &state.session_secret)
                || state.session_id.iter().all(|b| *b == 0)
                || state.session_secret.iter().all(|b| *b == 0)
            {
                return Err(libc::EPROTO);
            }
            let mut hello = [0; size_of::<protocol::TLShareHelloWire>()];
            put_u32(&mut hello, 0, protocol::TLShareHelloMagic as u32);
            put_u32(&mut hello, 4, protocol::TLShareProtocolVersion as u32);
            let access = if i.write {
                protocol::TLShareFlagReadWrite as u64
            } else {
                0
            };
            put_u32(
                &mut hello,
                8,
                (protocol::TLShareFlagMetadataOnly as u64
                    | protocol::TLShareFlagBulkTCP as u64
                    | access) as u32,
            );
            hello[16..32].copy_from_slice(&i.share);
            hello[32..48].copy_from_slice(&i.trust);
            hello[48..64].copy_from_slice(&state.session_id);
            hello[64..96].copy_from_slice(&state.session_secret);
            let mut config = [0; size_of::<protocol::TLShareConfigWire>()];
            for (wire, writing) in [(&mut hello[..], true), (&mut config[..], false)] {
                // SAFETY: this local record is borrowed only until transfer returns.
                let code =
                    unsafe { control.transfer(wire.as_mut_ptr(), wire.len(), writing, None) };
                if code != 0 {
                    return Err(code);
                }
            }
            let status = u32_at(&config, 8);
            if u32_at(&config, 0) as u64 != protocol::TLShareConfigMagic as u64
                || u32_at(&config, 4) as u64 != protocol::TLShareProtocolVersion as u64
            {
                return Err(libc::EPROTO);
            }
            if status != 0 {
                return Err(status as c_int);
            }
            let name = u32_at(&config, 32) as usize;
            if u32_at(&config, 12) as u64 != protocol::TLShareFlagMetadataOnly as u64 | access
                || u32_at(&config, 116) as u64 != protocol::TLShareTransportTCP as u64
                || u32_at(&config, 120) != 0
                || config[36..52].iter().any(|b| *b != 0)
                || u32_at(&config, 16) as u64 != protocol::TLShareSlotBytes as u64
                || u32_at(&config, 20) as u64 != protocol::TLShareDepth as u64
                || u32_at(&config, 24) as u64 != protocol::TLShareMaximumRetries as u64
                || u32_at(&config, 28) as u64 != protocol::TLShareAckEveryBatches as u64
                || name == 0
                || name > 64
                || !equal(&config[124..140], &i.share)
                || !equal(&config[140..156], &i.trust)
                || !equal(&config[156..172], &state.session_id)
                || !equal(&config[172..204], &state.session_secret)
                || std::str::from_utf8(&config[52..52 + name]).is_err()
                || self.share_name() != config[52..52 + name]
            {
                return Err(libc::EPROTO);
            }
            // SAFETY: complete authenticated handshake; install before watch start.
            unsafe { channel.install(control) };
            // SAFETY: the metadata monitor pins the owned control through the
            // source's creation; the primary monitor is held.
            let watched = unsafe { self.start_metadata_watch(channel.control().as_deref()) };
            if let Err((message, code)) = watched {
                failure = Some(Failure::new(message, code));
                return Err(libc::EIO);
            }
            Ok(())
        })();
        if let Err(code) = result {
            // SAFETY: no metadata transaction was published; stop partially owned state.
            unsafe { channel.stop() };
            return Err(failure.unwrap_or(Failure::new(c"metadata sibling handshake failed", code)));
        }
        Ok(())
    }
}
impl NativeFailure {
    /// The failure a lane reader's connect gave, back from native.
    ///
    /// # Safety
    /// A non-null message is static text.
    unsafe fn static_failure(&self) -> Failure {
        Failure {
            code: if self.code == 0 { libc::EIO } else { self.code },
            // SAFETY: the caller's contract.
            message: (!self.message.is_null()).then(|| unsafe { CStr::from_ptr(self.message) }),
        }
    }
}

/// Authenticates the reader's first control channel, `descriptor`, which the
/// call consumes, over the route native holds; a primary starts its watch.
///
/// # Safety
/// `reader` is live and its native owner retained through the call;
/// `failure` is null or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReaderConnect(
    reader: *const Reader,
    descriptor: c_int,
    failure: *mut NativeFailure,
) -> bool {
    // SAFETY: the caller's contract.
    let reader = unsafe { &*reader };
    let _held = reader.session().monitor();
    let input = reader.input(reader.requested_write(), reader.requested_tcp());
    // SAFETY: the monitor is held; the handshake consumes the descriptor.
    unsafe { export(reader.connect_locked(descriptor, &input), failure) }
}
/// Admits the read lanes at the `count` broker sockets `sockets`, UTF-8
/// paths borrowed for the call.
///
/// # Safety
/// As for RotorFSReaderConnect; `sockets` is readable for `count` texts.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReaderAdmitLanes(
    reader: *const Reader,
    sockets: *const Text,
    count: usize,
    failure: *mut NativeFailure,
) -> bool {
    // SAFETY: the caller's contract.
    let reader = unsafe { &*reader };
    let sockets: Vec<Vec<u8>> = (0..count)
        // SAFETY: the caller's readable texts.
        .map(|index| unsafe { (*sockets.add(index)).bytes() }.map_or_else(Vec::new, <[u8]>::to_vec))
        .collect();
    let _held = reader.session().monitor();
    // SAFETY: the monitor is held.
    unsafe { export(reader.admit_locked(&sockets), failure) }
}
/// Admits the session's write lanes at `count` broker sockets, one for each
/// read lane, or none (Core/RotorFSCore.h).
///
/// # Safety
/// As for RotorFSReaderConnect; `sockets` is readable for `count` texts.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReaderAdmitWriteLanes(
    reader: *const Reader,
    sockets: *const Text,
    count: usize,
    failure: *mut NativeFailure,
) -> bool {
    // SAFETY: the caller's contract.
    let reader = unsafe { &*reader };
    let sockets: Vec<Vec<u8>> = (0..count)
        // SAFETY: the caller's readable texts.
        .map(|index| unsafe { (*sockets.add(index)).bytes() }.map_or_else(Vec::new, <[u8]>::to_vec))
        .collect();
    let _held = reader.session().monitor();
    // SAFETY: the monitor is held.
    unsafe { export(reader.admit_write_lanes_locked(&sockets), failure) }
}
/// Attaches the metadata sibling at the broker socket `socket`, a UTF-8 path
/// borrowed for the call, empty for none.
///
/// # Safety
/// As for RotorFSReaderConnect; `socket`'s bytes are readable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReaderAttachMetadata(
    reader: *const Reader,
    socket: Text,
    failure: *mut NativeFailure,
) -> bool {
    // SAFETY: the caller's contract.
    let reader = unsafe { &*reader };
    // SAFETY: the caller's readable path.
    let socket = unsafe { socket.bytes() }.map_or_else(Vec::new, <[u8]>::to_vec);
    let _held = reader.session().monitor();
    // SAFETY: the monitor is held.
    unsafe { export(reader.attach_metadata_locked(&socket), failure) }
}
#[cfg(test)]
#[path = "handshake_tests.rs"]
mod tests;
