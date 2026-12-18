//! The Agent's part of an RDMA lane, which attaches to a link, hosted in
//! this process through the core's C interface, as the Agent's Swift hosts
//! it.
//!
//! `Folder::attach` is the Agent's attach of one folder's lane
//! (RotorFSLinkAttach): it ensures the link to the peer over the lane's
//! route and makes the folder's region. When the link has to be made, the
//! core calls back for a channel to the peer's share server, which here is
//! one end of a Unix socket pair whose other end a case's link server
//! answers, plainly, as past TLS; the link's queue pair is one of the
//! made-up devices (verbs.rs), armed for the thread that makes the link. The
//! folder's region and the link's ID go into the lane's credential.
//!
//! `Folder::relay` is the Agent's relay of the lane's control channel
//! (RotorFSRelayCreateBound), between the socket the reader holds and the
//! share server's side, another Unix socket pair. Two threads pump it. The
//! relay binds the folder to the channel the server's config names as that
//! config passes. When the relay ends, the folder is detached
//! (RotorFSLinkDetach), as the Agent detaches it, and the last folder's
//! detach retires the link. A case can detach a folder itself, bind it to a
//! config of its own, and ask whether a link to a peer is up
//! (RotorFSLinkProved). A case can rewrite a cell the Agent handed the
//! folder's reader, where it is: in the link's slab.
use crate::{
    core::Region,
    hooks::Signal,
    verbs::{self, Endpoint},
};
use rotorfs_core::protocol;
use std::{
    ffi::{CString, c_char, c_int, c_void},
    io::{Read, Write},
    net::Shutdown,
    os::{
        fd::{AsRawFd, IntoRawFd},
        unix::net::UnixStream,
    },
    ptr,
    sync::{
        Arc, Mutex,
        atomic::{AtomicI32, AtomicU32, AtomicUsize, Ordering},
    },
    thread,
};

/// `RotorFSChannelIO`.
#[repr(C)]
struct ChannelTable {
    read: unsafe extern "C" fn(*mut c_void, *mut u8, usize, c_int) -> isize,
    write: unsafe extern "C" fn(*mut c_void, *const u8, usize, c_int) -> c_int,
    finish: unsafe extern "C" fn(*mut c_void, c_int) -> c_int,
    wait_readable: unsafe extern "C" fn(*mut c_void, c_int) -> c_int,
    peer_closed: unsafe extern "C" fn(*mut c_void) -> c_int,
    cancel: unsafe extern "C" fn(*mut c_void),
    retain: unsafe extern "C" fn(*mut c_void) -> *mut c_void,
    release: unsafe extern "C" fn(*mut c_void),
    link_class: unsafe extern "C" fn(*mut c_void) -> *const c_char,
    peer_fingerprint: unsafe extern "C" fn(*mut c_void, *mut c_char) -> c_int,
    peer_certificate: unsafe extern "C" fn(*mut c_void, *mut u8, *mut usize) -> c_int,
    arrival_interface: unsafe extern "C" fn(*mut c_void, *mut c_char) -> c_int,
}
/// The connect of `RotorFSLinkConfig`.
type Connect = unsafe extern "C" fn(
    *mut c_void,
    *const c_char,
    u16,
    *const c_char,
    c_int,
    *mut c_int,
) -> *mut c_void;
/// `RotorFSLinkConfig`.
#[repr(C)]
struct LinkConfig {
    address: *const c_char,
    port: u16,
    device: *const c_char,
    peer_fingerprint: *const c_char,
    local_gid: [u8; 16],
    remote_gid: [u8; 16],
    trust: [u8; 16],
    share: [u8; 16],
    region_name: *const c_char,
    channel_io: *const ChannelTable,
    context: *mut c_void,
    connect: Option<Connect>,
    stop: *const AtomicI32,
    deadline: f64,
}
/// `RotorFSLinkAttachment`.
#[repr(C)]
struct Attachment {
    folder: *const c_void,
    region_bytes: u64,
    link_id: [u8; 16],
}
/// `RotorFSRelayIO`.
#[repr(C)]
struct RelayIo {
    write: unsafe extern "C" fn(*mut c_void, *const c_void, usize) -> bool,
    read: unsafe extern "C" fn(*mut c_void, *mut c_void, Consume) -> c_int,
    cancel: unsafe extern "C" fn(*mut c_void),
    release: unsafe extern "C" fn(*mut c_void),
}
type Consume = unsafe extern "C" fn(*mut c_void, *const c_void, usize) -> bool;
const _: () = assert!(size_of::<ChannelTable>() == 96);
const _: () = assert!(size_of::<LinkConfig>() == 144);
const _: () = assert!(size_of::<Attachment>() == 32);
const _: () = assert!(size_of::<RelayIo>() == 32);

unsafe extern "C" {
    fn RotorFSLinkAttach(config: *const LinkConfig, out: *mut Attachment) -> c_int;
    fn RotorFSLinkAttachWriter(config: *const LinkConfig, out: *mut Attachment) -> c_int;
    fn RotorFSLinkBind(folder: *const c_void, config: *const u8, length: usize) -> c_int;
    fn RotorFSLinkDetach(folder: *const c_void);
    fn RotorFSLinkProved(
        peer_fingerprint: *const c_char,
        device: *const c_char,
        local_gid: *mut u8,
        remote_gid: *mut u8,
    ) -> bool;
    fn RotorFSRelayCreateBound(
        fd: c_int,
        remote: *mut c_void,
        io: *const RelayIo,
        folder: *const c_void,
    ) -> *mut c_void;
    fn RotorFSRelayPump(relay: *const c_void, upload: bool);
    fn RotorFSRelayCancel(relay: *const c_void);
    fn RotorFSRelayDestroy(relay: *mut c_void);
}

// MARK: The link hello's channel

/// A channel to the peer's share server, as the host retains it: one end of
/// a Unix socket pair, and the fingerprint its TLS peer would present.
struct Channel {
    stream: UnixStream,
    fingerprint: [u8; 64],
    references: AtomicUsize,
}
/// The channel a table entry is given.
///
/// # Safety
/// `channel` is one `dial` handed out and the core still retains.
unsafe fn channel<'a>(channel: *mut c_void) -> &'a Channel {
    // SAFETY: the caller's retained channel.
    unsafe { &*channel.cast::<Channel>() }
}
/// The errno of an I/O error, EIO when it has none.
fn errno(error: &std::io::Error) -> c_int {
    error.raw_os_error().unwrap_or(libc::EIO)
}
/// Whether `stream` has bytes to read, or its end, within `milliseconds`.
fn readable(stream: &UnixStream, milliseconds: c_int) -> Result<bool, c_int> {
    let mut pending = libc::pollfd {
        fd: stream.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    // SAFETY: one exclusive record.
    match unsafe { libc::poll(&mut pending, 1, milliseconds) } {
        ready if ready < 0 => Err(errno(&std::io::Error::last_os_error())),
        ready => Ok(ready > 0),
    }
}
unsafe extern "C" fn channel_read(
    context: *mut c_void,
    bytes: *mut u8,
    length: usize,
    timeout: c_int,
) -> isize {
    // SAFETY: the core's retained channel and its writable range.
    let (channel, bytes) = unsafe {
        (
            channel(context),
            std::slice::from_raw_parts_mut(bytes, length),
        )
    };
    match readable(&channel.stream, timeout) {
        Err(code) => return -(code as isize),
        Ok(false) => return 0,
        Ok(true) => {}
    }
    match (&channel.stream).read(bytes) {
        // The end of the channel is no timeout.
        Ok(0) => -(libc::ECONNRESET as isize),
        Ok(count) => count as isize,
        Err(error) => -(errno(&error) as isize),
    }
}
unsafe extern "C" fn channel_write(
    context: *mut c_void,
    bytes: *const u8,
    length: usize,
    _: c_int,
) -> c_int {
    // SAFETY: the core's retained channel and its readable range.
    let (channel, bytes) = unsafe { (channel(context), std::slice::from_raw_parts(bytes, length)) };
    match (&channel.stream).write_all(bytes) {
        Ok(()) => 0,
        Err(error) => errno(&error),
    }
}
unsafe extern "C" fn channel_finish(_: *mut c_void, _: c_int) -> c_int {
    0
}
unsafe extern "C" fn channel_wait(context: *mut c_void, timeout: c_int) -> c_int {
    // SAFETY: the core's retained channel.
    match readable(&unsafe { channel(context) }.stream, timeout) {
        Ok(ready) => c_int::from(ready),
        Err(code) => -code,
    }
}
unsafe extern "C" fn channel_closed(_: *mut c_void) -> c_int {
    0
}
unsafe extern "C" fn channel_cancel(context: *mut c_void) {
    // SAFETY: the core's retained channel.
    let _ = unsafe { channel(context) }.stream.shutdown(Shutdown::Both);
}
unsafe extern "C" fn channel_retain(context: *mut c_void) -> *mut c_void {
    // SAFETY: the core's retained channel.
    unsafe { channel(context) }
        .references
        .fetch_add(1, Ordering::SeqCst);
    context
}
unsafe extern "C" fn channel_release(context: *mut c_void) {
    // SAFETY: the core's retained channel, which the last release frees.
    unsafe {
        if channel(context).references.fetch_sub(1, Ordering::SeqCst) == 1 {
            drop(Box::from_raw(context.cast::<Channel>()));
        }
    }
}
unsafe extern "C" fn channel_class(_: *mut c_void) -> *const c_char {
    c"thunderbolt".as_ptr()
}
unsafe extern "C" fn channel_fingerprint(context: *mut c_void, text: *mut c_char) -> c_int {
    // SAFETY: the core's retained channel and its 65 writable bytes.
    unsafe {
        let fingerprint = &channel(context).fingerprint;
        ptr::copy_nonoverlapping(fingerprint.as_ptr(), text.cast::<u8>(), fingerprint.len());
        *text.add(fingerprint.len()) = 0;
    }
    0
}
unsafe extern "C" fn channel_certificate(_: *mut c_void, _: *mut u8, _: *mut usize) -> c_int {
    libc::ENOTSUP
}
unsafe extern "C" fn channel_interface(_: *mut c_void, _: *mut c_char) -> c_int {
    libc::ENOTSUP
}
static CHANNEL_IO: ChannelTable = ChannelTable {
    read: channel_read,
    write: channel_write,
    finish: channel_finish,
    wait_readable: channel_wait,
    peer_closed: channel_closed,
    cancel: channel_cancel,
    retain: channel_retain,
    release: channel_release,
    link_class: channel_class,
    peer_fingerprint: channel_fingerprint,
    peer_certificate: channel_certificate,
    arrival_interface: channel_interface,
};

/// The share server's side of a link hello's channel, which a case serves.
pub(crate) type LinkServer = Box<dyn FnOnce(UnixStream) + Send>;
/// What an attach's connect needs when the link has to be made: the route
/// whose device it arms, the fingerprint the channel's peer presents, the
/// case's server for the channel's other end, and where the armed device
/// goes.
struct Dial<'a> {
    route: &'a Route,
    fingerprint: [u8; 64],
    server: Mutex<Option<LinkServer>>,
    endpoint: Mutex<Option<&'static Endpoint>>,
}
/// Opens the link hello's channel: the core calls it only when the link has
/// to be made, on the thread that then creates the link's queue pair, so
/// the device that queue pair opens is armed here.
unsafe extern "C" fn dial(
    context: *mut c_void,
    _: *const c_char,
    _: u16,
    _: *const c_char,
    _: c_int,
    error: *mut c_int,
) -> *mut c_void {
    // SAFETY: the attach's own record, live through the attach.
    let dial = unsafe { &*context.cast::<Dial>() };
    let Some(server) = dial.server.lock().unwrap().take() else {
        // SAFETY: the core's writable error.
        unsafe { *error = libc::ECONNREFUSED };
        return ptr::null_mut();
    };
    let (local, remote) = UnixStream::pair().unwrap();
    thread::spawn(move || server(remote));
    let route = dial.route;
    *dial.endpoint.lock().unwrap() =
        Some(verbs::arm_link(&route.device, route.client, route.server));
    Box::into_raw(Box::new(Channel {
        stream: local,
        fingerprint: dial.fingerprint,
        references: AtomicUsize::new(1),
    }))
    .cast()
}

// MARK: Folders

/// The route of a lane and of the link it attaches to: the RDMA device of
/// this Mac and the two GIDs.
#[derive(Clone)]
pub(crate) struct Route {
    pub(crate) device: Vec<u8>,
    pub(crate) client: [u8; 16],
    pub(crate) server: [u8; 16],
}
impl Route {
    /// The route of read lane `index`, as its fixtures' credentials name it:
    /// lane 0 is the test route of a primary.
    pub(crate) fn lane(index: u8) -> Self {
        let (client, server) = crate::peer::lane_gids(index);
        let device = if index == 0 {
            b"rdma_test".to_vec()
        } else {
            format!("rdma_en{}", index + 7).into_bytes()
        };
        Self {
            device,
            client,
            server,
        }
    }
}
/// The peer a link goes to: the fingerprint of its certificate, 64
/// hexadecimal digits. Each case has a peer of its own, so the links of one
/// case are no other case's.
#[derive(Clone, Copy)]
pub(crate) struct Peer(pub(crate) [u8; 64]);
impl Peer {
    pub(crate) fn new() -> Self {
        static NEXT: AtomicU32 = AtomicU32::new(1);
        let text = format!("{:064x}", NEXT.fetch_add(1, Ordering::Relaxed));
        Self(text.as_bytes().try_into().unwrap())
    }
    /// Whether a link to the peer is up on `route`'s device, with that
    /// route's GIDs.
    pub(crate) fn linked(&self, route: &Route) -> bool {
        let fingerprint = CString::new(self.0).unwrap();
        let device = CString::new(route.device.clone()).unwrap();
        let (mut local, mut remote) = ([0u8; 16], [0u8; 16]);
        // SAFETY: two terminated strings and two 16-byte outputs.
        let up = unsafe {
            RotorFSLinkProved(
                fingerprint.as_ptr(),
                device.as_ptr(),
                local.as_mut_ptr(),
                remote.as_mut_ptr(),
            )
        };
        if up {
            assert_eq!((local, remote), (route.client, route.server));
        }
        up
    }
}

struct Inner {
    /// The reference RotorFSLinkAttach handed out, until the folder is
    /// detached.
    handle: Mutex<Option<usize>>,
    region: Region,
    name: CString,
    /// The made-up device of the link's queue pair, when this attach made
    /// the link.
    endpoint: Option<&'static Endpoint>,
    /// Signalled once the folder's relay ended and the folder was detached.
    ended: Signal,
    /// The case's own mapping of the region, from before its name went:
    /// its address.
    mapping: usize,
}
impl Drop for Inner {
    fn drop(&mut self) {
        if let Some(handle) = self.handle.get_mut().unwrap().take() {
            // SAFETY: the reference the attach handed out, given back once.
            unsafe { RotorFSLinkDetach(ptr::without_provenance(handle)) };
        }
        // SAFETY: the mapping `attach` made, which nothing reads any more.
        unsafe {
            libc::munmap(
                ptr::without_provenance_mut(self.mapping),
                self.region.bytes as usize,
            )
        };
    }
}
/// One folder's lane as the Agent holds it: its attachment to a link, with
/// its region. The last value lets the folder go, if nothing did before.
#[derive(Clone)]
pub(crate) struct Folder(Arc<Inner>);
impl Folder {
    /// Attaches a folder of `share` under `trust` to the link to `peer`
    /// over `route`, as the Agent does for a lane's credential. `link`
    /// serves the share server's side of the link hello, and is called
    /// only when the link has to be made. The errno of a refused attach.
    pub(crate) fn attach(
        peer: Peer,
        route: &Route,
        trust: [u8; 16],
        share: [u8; 16],
        link: impl FnOnce(UnixStream) + Send + 'static,
    ) -> Result<Self, c_int> {
        Self::attach_as(peer, route, trust, share, link, false)
    }
    /// Attaches a write lane's folder to the link to `peer` over `route`,
    /// which its read lane on that route made: the Agent's
    /// RotorFSLinkAttachWriter. The errno of a refused attach.
    pub(crate) fn attach_writer(
        peer: Peer,
        route: &Route,
        trust: [u8; 16],
        share: [u8; 16],
    ) -> Result<Self, c_int> {
        let link = |_| panic!("a write lane's link is its read lane's");
        Self::attach_as(peer, route, trust, share, link, true)
    }
    fn attach_as(
        peer: Peer,
        route: &Route,
        trust: [u8; 16],
        share: [u8; 16],
        link: impl FnOnce(UnixStream) + Send + 'static,
        writes: bool,
    ) -> Result<Self, c_int> {
        static NEXT: AtomicU32 = AtomicU32::new(1);
        let name = CString::new(format!(
            "rfs.t{}.{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ))
        .unwrap();
        // A run that was killed leaves its names, and a later process may
        // have its ID: such a name goes before the attach makes the region.
        // SAFETY: a terminated name.
        unsafe { libc::shm_unlink(name.as_ptr()) };
        let dial_context = Dial {
            route,
            fingerprint: peer.0,
            server: Mutex::new(Some(Box::new(link))),
            endpoint: Mutex::new(None),
        };
        let fingerprint = CString::new(peer.0).unwrap();
        let device = CString::new(route.device.clone()).unwrap();
        let stop = AtomicI32::new(0);
        let config = LinkConfig {
            address: c"127.0.0.1".as_ptr(),
            port: 7001,
            device: device.as_ptr(),
            peer_fingerprint: fingerprint.as_ptr(),
            local_gid: route.client,
            remote_gid: route.server,
            trust,
            share,
            region_name: name.as_ptr(),
            channel_io: &CHANNEL_IO,
            context: ptr::from_ref(&dial_context).cast_mut().cast(),
            connect: Some(dial),
            stop: &stop,
            deadline: 0.,
        };
        let mut attached = Attachment {
            folder: ptr::null(),
            region_bytes: 0,
            link_id: [0; 16],
        };
        // SAFETY: a complete configuration whose strings, table and context
        // live through the call, and a writable output.
        let code = unsafe {
            if writes {
                RotorFSLinkAttachWriter(&config, &mut attached)
            } else {
                RotorFSLinkAttach(&config, &mut attached)
            }
        };
        if code != 0 {
            assert!(attached.folder.is_null() && attached.region_bytes == 0);
            return Err(code);
        }
        assert!(!attached.folder.is_null() && attached.region_bytes != 0);
        let mut region = Region {
            name: [0; 32],
            bytes: attached.region_bytes,
            link: attached.link_id,
        };
        region.name[..name.as_bytes().len()].copy_from_slice(name.as_bytes());
        let endpoint = dial_context.endpoint.lock().unwrap().take();
        // SAFETY: the object the attach just made, mapped whole; the
        // descriptor is closed once the mapping holds the object.
        let mapping = unsafe {
            let descriptor = libc::shm_open(name.as_ptr(), libc::O_RDWR);
            assert!(
                descriptor >= 0,
                "the region's name is a shared memory object"
            );
            let mapping = libc::mmap(
                ptr::null_mut(),
                region.bytes as usize,
                libc::PROT_READ | libc::PROT_WRITE,
                libc::MAP_SHARED,
                descriptor,
                0,
            );
            libc::close(descriptor);
            assert_ne!(mapping, libc::MAP_FAILED, "the region is mapped");
            mapping.addr()
        };
        Ok(Self(Arc::new(Inner {
            handle: Mutex::new(Some(attached.folder.addr())),
            region,
            name,
            endpoint,
            ended: Signal::new(),
            mapping,
        })))
    }
    /// The folder's region and its link's ID, as its credential names them.
    pub(crate) fn region(&self) -> Region {
        self.0.region
    }
    /// The made-up device of the link's queue pair, when this folder's
    /// attach made the link.
    pub(crate) fn endpoint(&self) -> Option<&'static Endpoint> {
        self.0.endpoint
    }
    /// Writes `bytes` at `offset` of the cell at `cell` in the link's
    /// slab: a cell the Agent handed the lane's reader, which reads it
    /// there and nowhere else, and which a damaged Agent could have left
    /// wrong. The link is up and the folder holds the cell's slot, so the
    /// slab still holds the cell.
    pub(crate) fn rewrite(&self, cell: usize, offset: usize, bytes: &[u8]) {
        // SAFETY: a cell the link's lane received, in the slab the link
        // keeps while it is up, which no receive is posted in while the
        // folder holds it.
        unsafe {
            ptr::copy_nonoverlapping(
                bytes.as_ptr(),
                ptr::without_provenance_mut::<u8>(cell).add(offset),
                bytes.len(),
            );
        }
    }
    /// Whether the region's name still names a shared memory object.
    pub(crate) fn named(&self) -> bool {
        // SAFETY: a terminated name; the descriptor, if any, is closed.
        unsafe {
            let descriptor = libc::shm_open(self.0.name.as_ptr(), libc::O_RDONLY);
            if descriptor >= 0 {
                libc::close(descriptor);
            }
            descriptor >= 0
        }
    }
    /// Binds the folder to the channel `config` names, as the relay does
    /// when the config passes: 0, or the errno.
    pub(crate) fn bind(&self, config: &[u8]) -> c_int {
        let handle = self.0.handle.lock().unwrap();
        let folder = handle.expect("a folder that was not detached");
        // SAFETY: the live attachment, held through the call, and the
        // config's readable bytes.
        unsafe {
            RotorFSLinkBind(
                ptr::without_provenance(folder),
                config.as_ptr(),
                config.len(),
            )
        }
    }
    /// Lets the folder go, as the Agent does when its relay ends, unless it
    /// already went: whether this call did.
    pub(crate) fn detach(&self) -> bool {
        let handle = self.0.handle.lock().unwrap().take();
        if let Some(handle) = handle {
            // SAFETY: the reference the attach handed out, given back once.
            unsafe { RotorFSLinkDetach(ptr::without_provenance(handle)) };
        }
        handle.is_some()
    }
    /// The Agent's relay of the lane's control channel, bound to the
    /// folder: `local` is the Agent's end of the socket the reader holds,
    /// and the result is the share server's end. The relay runs until
    /// either side ends; the folder is then detached.
    pub(crate) fn relay(&self, local: UnixStream) -> UnixStream {
        let (remote, server) = UnixStream::pair().unwrap();
        let remote = Box::into_raw(Box::new(remote));
        let relay = {
            let handle = self.0.handle.lock().unwrap();
            let folder = handle.expect("a folder that was not detached");
            // SAFETY: a connected descriptor the relay takes, a remote it
            // releases, a static table and the live attachment.
            unsafe {
                RotorFSRelayCreateBound(
                    local.into_raw_fd(),
                    remote.cast(),
                    &RELAY_IO,
                    ptr::without_provenance(folder),
                )
            }
        };
        assert!(!relay.is_null(), "the relay is created");
        let relay = relay.addr();
        let folder = self.clone();
        thread::spawn(move || {
            let pumps: Vec<_> = [true, false]
                .into_iter()
                .map(|upload| {
                    thread::spawn(move || {
                        let relay = ptr::without_provenance::<c_void>(relay);
                        // SAFETY: the live relay, destroyed only after both
                        // pumps returned. A pump that ends stops the other.
                        unsafe {
                            RotorFSRelayPump(relay, upload);
                            RotorFSRelayCancel(relay);
                        }
                    })
                })
                .collect();
            for pump in pumps {
                pump.join().unwrap();
            }
            // SAFETY: both pumps returned.
            unsafe { RotorFSRelayDestroy(ptr::without_provenance_mut(relay)) };
            folder.detach();
            folder.0.ended.signal();
        });
        server
    }
    /// Waits, up to HORIZON, for the folder's relay to end and the folder to
    /// be detached, then checks that nothing of it is left: its region has
    /// no name.
    pub(crate) fn assert_released(&self) {
        assert!(
            self.0.ended.wait(),
            "the folder's relay ended and the folder was detached"
        );
        // It stays ended for the next that asks.
        self.0.ended.signal();
        assert!(self.0.handle.lock().unwrap().is_none());
        assert!(!self.named(), "the region's name is unlinked");
    }
}

// MARK: The relay's remote

/// The relay's remote, as the host retains it: the Agent's end of the
/// socket pair to the share server.
unsafe fn remote<'a>(remote: *mut c_void) -> &'a UnixStream {
    // SAFETY: the box `relay` leaked, which the relay's release frees.
    unsafe { &*remote.cast::<UnixStream>() }
}
unsafe extern "C" fn remote_write(
    context: *mut c_void,
    bytes: *const c_void,
    length: usize,
) -> bool {
    // SAFETY: the relay's remote and its readable chunk.
    let (mut stream, bytes) = unsafe {
        (
            remote(context),
            std::slice::from_raw_parts(bytes.cast(), length),
        )
    };
    stream.write_all(bytes).is_ok()
}
unsafe extern "C" fn remote_read(
    context: *mut c_void,
    relay: *mut c_void,
    consume: Consume,
) -> c_int {
    let mut bytes = [0u8; 16 * 1024];
    // SAFETY: the relay's remote.
    let mut stream = unsafe { remote(context) };
    match stream.read(&mut bytes) {
        Ok(count) if count > 0 => {
            // SAFETY: the relay's own consumer, given its relay and bytes
            // that live through the call.
            c_int::from(unsafe { consume(relay, bytes.as_ptr().cast(), count) })
        }
        _ => 0,
    }
}
unsafe extern "C" fn remote_cancel(context: *mut c_void) {
    // SAFETY: the relay's remote.
    let _ = unsafe { remote(context) }.shutdown(Shutdown::Both);
}
unsafe extern "C" fn remote_release(context: *mut c_void) {
    // SAFETY: the box `relay` leaked, freed once.
    drop(unsafe { Box::from_raw(context.cast::<UnixStream>()) });
}
static RELAY_IO: RelayIo = RelayIo {
    write: remote_write,
    read: remote_read,
    cancel: remote_cancel,
    release: remote_release,
};

/// A config that a share server answers an attaching hello with when it no
/// longer has the link: its status alone is read.
pub(crate) fn stale_config() -> Vec<u8> {
    let mut wire = vec![0; size_of::<protocol::TLShareConfigWire>()];
    wire[0..4].copy_from_slice(&(protocol::TLShareConfigMagic as u32).to_be_bytes());
    wire[4..8].copy_from_slice(&(protocol::TLShareProtocolVersion as u32).to_be_bytes());
    wire[8..12].copy_from_slice(&(libc::ESTALE as u32).to_be_bytes());
    wire
}
/// Retires the link to `peer` over `route`, which is up with no folder on
/// it: a folder attached to it for the purpose is bound to a config that
/// says the server no longer has the link, which retires it, and let go.
/// A link nothing was ever attached to would otherwise stay for its ten
/// seconds.
pub(crate) fn retire_link(peer: Peer, route: &Route, trust: [u8; 16], share: [u8; 16]) {
    assert!(peer.linked(route), "the link is up");
    let folder = Folder::attach(peer, route, trust, share, |_| {
        panic!("a link that is up needs no hello")
    })
    .expect("a folder attaches to the link that is up");
    assert_eq!(folder.bind(&stale_config()), libc::ESTALE);
    assert!(folder.detach());
    assert!(!folder.named());
    assert!(
        crate::peer::eventually(|| !peer.linked(route)),
        "the link retired"
    );
}
