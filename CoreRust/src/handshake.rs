//! Client authentication, fixed-transport handshake, lane admission and the
//! metadata sibling. The reader's identity, the control socket, its watch, the
//! verbs and the broker requests are the core's own; native keeps the RDMA
//! route and the owner's custody and builds lane readers (RotorFSReaderNativeIO).
//! Every entry here runs under the reader's monitor, and no mutable Rust state
//! reference spans a callback or teardown.
use crate::{
    big_endian::{put_u32, u32_at},
    broker::{self, Credential},
    file_state::Object,
    protocol,
    reader::{Bytes, Config, Failure, Lane, NativeFailure, Reader, Route, Text, export},
};
use std::{
    ffi::{CStr, CString, c_int},
    os::fd::IntoRawFd,
    ptr,
    sync::{Mutex, PoisonError},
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
    pub(crate) count: u32,
    pub(crate) index: u32,
    pub(crate) trust_present: bool,
    pub(crate) share_present: bool,
    pub(crate) device_present: bool,
    pub(crate) tcp: bool,
    pub(crate) write: bool,
}
fn equal(left: &[u8], right: &[u8]) -> bool {
    left.len() == right.len()
        && left
            .iter()
            .zip(right)
            .fold(0, |difference, (a, b)| difference | (a ^ b))
            == 0
}
/// What an endpoint that could not be created reports, by the step that
/// failed; a device that cannot serve is named as `device`, the one asked for.
fn setup_failure(setup: &crate::endpoint::Setup, device: Option<&CStr>) -> Failure {
    const ALLOCATION: [&CStr; 10] = [
        c"RDMA allocation failed at stage 0",
        c"RDMA allocation failed at stage 1",
        c"RDMA allocation failed at stage 2",
        c"RDMA allocation failed at stage 3",
        c"RDMA allocation failed at stage 4",
        c"RDMA allocation failed at stage 5",
        c"RDMA allocation failed at stage 6",
        c"RDMA allocation failed at stage 7",
        c"RDMA allocation failed at stage 8",
        c"RDMA allocation failed at stage 9",
    ];
    let message = match setup.stage {
        1 => c"prior RDMA resources have not completed teardown",
        2 => c"ibv_get_device_list failed",
        3 => selected_device(device),
        5 => ALLOCATION
            .get(setup.created.stage as usize)
            .copied()
            .unwrap_or(c"RDMA allocation failed"),
        _ => c"invalid RDMA buffer geometry",
    };
    Failure::new(message, setup.error)
}
/// The words for a selected device that cannot serve, naming `device`. Each
/// name's words are made once and kept for the life of the process, so they
/// are static text like every other failure's; a Mac has a handful of RDMA
/// devices, and past `NAMED` distinct names the words name none.
fn selected_device(device: Option<&CStr>) -> &'static CStr {
    const UNNAMED: &CStr =
        c"Selected RDMA device is inactive, inaccessible, or its GID is changed or ambiguous";
    const NAMED: usize = 32;
    static NAMES: Mutex<Vec<&'static CStr>> = Mutex::new(Vec::new());
    let Some(text) = device.and_then(|device| {
        CString::new(format!(
            "Selected RDMA device '{}' is inactive, inaccessible, or its GID is changed or ambiguous",
            device.to_string_lossy()
        ))
        .ok()
    }) else {
        return UNNAMED;
    };
    let mut names = NAMES.lock().unwrap_or_else(PoisonError::into_inner);
    if let Some(known) = names.iter().find(|known| **known == text.as_c_str()) {
        return known;
    }
    if names.len() >= NAMED {
        return UNNAMED;
    }
    let text: &'static CStr = Box::leak(text.into_boxed_c_str());
    names.push(text);
    text
}
struct Handshake<'a> {
    reader: &'a Reader,
    input: Input,
}
impl Handshake<'_> {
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
            || (i.index > 0 && (i.parent_id.length != 16 || i.parent_secret.length != 32))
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
        } | if i.count > 1 {
            protocol::TLShareFlagStripedRead as u64
        } else {
            0
        };
        put_u32(&mut hello, 8, flags as u32);
        put_u32(
            &mut hello,
            12,
            if i.count > 1 {
                (i.count << 16) | i.index
            } else {
                0
            },
        );
        hello[16..32].copy_from_slice(&i.share);
        hello[32..48].copy_from_slice(&i.trust);
        if i.index > 0 {
            hello[48..64].copy_from_slice(&i.parent_id.bytes[..16]);
            hello[64..96].copy_from_slice(&i.parent_secret.bytes);
        }
        if !i.tcp {
            hello[96..112].copy_from_slice(&i.client.bytes[..16]);
            hello[112..128].copy_from_slice(&i.server.bytes[..16]);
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
        // SAFETY: owned scalar fields under the reader monitor. Preserve
        // publication order on rejected configurations as well as successful
        // initialization.
        unsafe {
            let state = &mut *reader.metadata.get();
            state.slot = slot;
            state.depth = depth;
            state.retries = retries;
        };
        if status != 0
            || name_length == 0
            || name_length > 64
            || slot as u64 != protocol::TLShareSlotBytes as u64
            || depth as u64 != protocol::TLShareDepth as u64
            || retries == 0
            || retries as u64 > protocol::TLShareMaximumRetries as u64
            || ack as u64 != protocol::TLShareAckEveryBatches as u64
            || !equal(&config[124..140], &i.share)
            || !equal(&config[140..156], &i.trust)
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
        if i.count > 1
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
        // SAFETY: native keeps the requested device's name through setup.
        let device = unsafe { (reader.native_io.device)(reader.native) };
        // SAFETY: immutable negotiated configuration under the monitor.
        let (slot, depth) = unsafe {
            let state = &*reader.metadata.get();
            (state.slot, state.depth)
        };
        // SAFETY: a complete input GID and the retained name; the endpoint
        // owns every acquired resource and fences failed retirement itself.
        let setup = unsafe {
            crate::endpoint::create(
                device,
                i.client.bytes[..16].try_into().unwrap(),
                slot,
                depth,
            )
        };
        if setup.error != 0 {
            // SAFETY: native keeps the name, when it gave one, through setup.
            let requested = (!device.is_null()).then(|| unsafe { CStr::from_ptr(device) });
            return Err(setup_failure(&setup, requested));
        }
        // SAFETY: the name lives as long as the owner's device list.
        let name = unsafe { CStr::from_ptr(setup.name) }.to_bytes();
        reader.set_device_name(name);
        // From here until cleanup retires the queue pair, the link watcher
        // fences the lane once its device loses its peer.
        reader.watch_link(name);
        // SAFETY: the unique owner transfers to native, which keeps it until
        // cleanup takes it back after the reader's workers join.
        unsafe { (reader.native_io.publish)(reader.native, &setup) };
        let deadline = crate::control::monotonic() + crate::verbs::TIMEOUT;
        let mut local = setup.peer;
        if u16::from_be_bytes(local[10..12].try_into().unwrap()) != 1
            || !equal(&local[20..36], &i.client.bytes[..16])
        {
            return Err(Failure::new(
                c"selected local RDMA route changed",
                libc::EPROTO,
            ));
        }
        put_u32(&mut local, 0, protocol::TLSharePeerMagic as u32);
        put_u32(&mut local, 4, protocol::TLShareProtocolVersion as u32);
        let mut remote = [0; size_of::<protocol::TLSharePeerWire>()];
        if !self.transfer(&mut local, true, Some(deadline))
            || !self.transfer(&mut remote, false, Some(deadline))
            || u32_at(&remote, 0) as u64 != protocol::TLSharePeerMagic as u64
            || u32_at(&remote, 4) as u64 != protocol::TLShareProtocolVersion as u64
            || u16::from_be_bytes(remote[10..12].try_into().unwrap()) != 1
            || !equal(&remote[20..36], &i.server.bytes[..16])
        {
            return Err(Failure::new(
                c"share RDMA peer exchange failed",
                libc::EPROTO,
            ));
        }
        put_u32(&mut remote, 0, protocol::TLRangePeerMagic as u32);
        put_u32(&mut remote, 4, protocol::TLRangeProtocolVersion as u32);
        // SAFETY: the new queue pair, in INIT with no posted work; no file
        // operation runs until the handshake returns.
        let connection =
            unsafe { crate::endpoint::connect(setup.created.view.qp, &setup.peer, &remote) };
        if let Err(refusal) = connection {
            return Err(Failure::new(refusal.message(), refusal.lane_error()));
        }
        // SAFETY: native published the view of the owner it now holds, and
        // the reader's monitor excludes any other operation.
        let mut transport = unsafe { reader.verbs() };
        transport.control = control;
        // SAFETY: new registered ring, fixed control and complete GID inputs;
        // failed proof leaves DMA storage owned until cleanup retires the QP.
        let proof = unsafe {
            crate::endpoint::prove(
                &transport,
                i.client.bytes.as_ptr(),
                i.server.bytes.as_ptr(),
                deadline,
            )
        };
        if proof.error != 0 {
            // SAFETY: endpoint diagnostics have static terminated lifetime.
            return Err(Failure::new(
                unsafe { CStr::from_ptr(proof.message) },
                proof.error,
            ));
        }
        // The server posted its uplink receive before Accepted: this QP's
        // uplink starts at sequence 1, and its first step rings the doorbell.
        reader.uplink.reset();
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
        && share.named_by(credential)
        && !route.overlaps(credential)
        && admitted
            .iter()
            .all(|prior| !Route::of(prior).overlaps(credential))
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
        if input.index == 0 {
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
                    lanes: count,
                    lane: lane as u32 + 1,
                    trust_present: true,
                    share_present: true,
                    broker_present: broker.is_some(),
                    write: writable,
                    tcp: false,
                };
                let lane_route = Route::of(&grant.value);
                let mut failure = NativeFailure::NONE;
                // SAFETY: the configuration's bytes live through the call;
                // native consumes the descriptor and returns a +1 owner.
                let child = unsafe {
                    (self.native_io.child)(
                        self.native,
                        &config,
                        &lane_route,
                        grant.control.map_or(-1, IntoRawFd::into_raw_fd),
                        &mut failure,
                    )
                };
                admitted.push(grant.value);
                if child.native.is_null() {
                    // SAFETY: a lane reader's failure is one its connect gave,
                    // whose text is static.
                    return Err(unsafe { failure.static_failure() });
                }
                assert!(!child.core.is_null(), "a connected lane reader has a core");
                children.push(Lane {
                    _native: Object {
                        pointer: child.native,
                        release: self.native_io.release,
                    },
                    reader: child.core,
                });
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
const _: () =
    assert!(size_of::<protocol::TLSharePeerWire>() == size_of::<protocol::TLRangePeerWire>());

#[cfg(test)]
#[path = "handshake_tests.rs"]
mod tests;
