//! The extension's broker client: confinement of the socket path, the peer's
//! identity, the request and response exchange over a real descriptor, and the
//! credential the response decodes to. Native code finds the App Group
//! container and hands over two paths as Foundation spells them; everything
//! here works on their bytes and calls Darwin directly, through rustix where
//! it wraps the call. The values and records below are the exchange's schema;
//! Core's header repeats them for the Agent's broker. The module is public so
//! the test binaries that answer as the Agent's broker build their responses
//! from the same schema.
use crate::big_endian::{put_u32, u16_at, u32_at, u64_at};
use crate::control::{Wait, enlarge_buffers, receive, set_nonblocking, transmit};
use rustix::{
    io::FdFlags,
    net::{
        AddressFamily, SocketAddrUnix, SocketType,
        sockopt::{self, Timeout},
    },
};
use std::{
    ffi::{CStr, CString, c_char, c_int, c_void},
    mem::offset_of,
    os::fd::{AsFd, AsRawFd, BorrowedFd, IntoRawFd, OwnedFd},
    ptr, slice,
    time::Duration,
};

header_constants! {
    TLConnectionBrokerProtocolVersion: c_int = 17;
    /// Explicit standing-volume access; the authenticated peer still grants
    /// it.
    TLConnectionBrokerReadOnlyIntentMagic: c_int = 0x544c494f;
    TLConnectionBrokerReadWriteIntentMagic: c_int = 0x544c4957;
    TLConnectionBrokerRequestMagic: c_int = 0x544c4351;
    TLConnectionBrokerTerminalMagic: c_int = 0x544c4354;
    TLConnectionBrokerResumeReportMagic: c_int = 0x544c4352;
    /// The mounted volume's standing request to hear of a handover: the
    /// broker keeps the connection and answers it only when the session is
    /// about to hand the volume over for a resume on another route
    /// (TLConnectionBrokerHandover...).
    TLConnectionBrokerHandoverNoticeMagic: c_int = 0x544c4348;
    /// 0x544c434e is reserved; the broker refuses it.
    TLConnectionBrokerResponseMagic: c_int = 0x544c4353;
    TLConnectionBrokerAddressBytes: c_int = 64;
    TLConnectionBrokerFallbackHostBytes: c_int = 256;
    TLConnectionBrokerShareNameBytes: c_int = 64;
    TLConnectionBrokerDeviceNameBytes: c_int = 64;
    TLConnectionBrokerMaximumReadLanes: c_int = 4;
    TLConnectionBrokerSocketPathBytes: c_int = 104;
    /// A region's name as a credential carries it: a C string, zero padded,
    /// of at most TLRegionNameBytes bytes before its terminator.
    TLConnectionBrokerRegionNameBytes: c_int = 32;
    TLConnectionBrokerFlagReadWrite: c_int = 1 << 0;
    TLConnectionBrokerFlagInitialTCP: c_int = 1 << 1;
    // What the mounted folder's module made of the one credential a resume
    // handed it. The module rebinds on that credential against the peer, and
    // only the module knows whether the handshake took: a share renamed or
    // downgraded to read-only, or a route that fails to come up, leaves the
    // module failed and still polling. The resuming session waits for
    // exactly one of these before it says the folder is back.
    TLConnectionBrokerResumeOutcomeResumed: c_int = 0;
    TLConnectionBrokerResumeOutcomeIdentityMismatch: c_int = 1;
    TLConnectionBrokerResumeOutcomeReadOnlyDowngrade: c_int = 2;
    TLConnectionBrokerResumeOutcomeTransportFailure: c_int = 3;
    // A handover, one word each way on the notice connection. The broker
    // sends Notice when its session is about to upgrade the folder's
    // connection to a new route; the volume answers Drained once every
    // operation admitted before it has run and every buffered write has
    // gone out on the old session, which it has then let go of, or Refused
    // when it cannot hand over (a session already failed, a volume
    // stopping).
    TLConnectionBrokerHandoverNotice: c_int = 1;
    TLConnectionBrokerHandoverDrained: c_int = 0;
    TLConnectionBrokerHandoverRefused: c_int = 1;
}

#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLConnectionBrokerRequestWire {
    pub magic: u32,
    pub version: u32,
    pub connectionID: [u8; 16],
}

/// The resume report: a request with the module's answer appended, so the
/// broker reads the request it already knows how to read and takes the
/// outcome only once the magic says one is there.
#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLConnectionBrokerResumeReportWire {
    pub magic: u32,
    pub version: u32,
    pub connectionID: [u8; 16],
    pub outcome: u32,
}

#[allow(non_snake_case)]
#[repr(C, packed)]
pub struct TLConnectionBrokerResponseWire {
    pub magic: u32,
    pub version: u32,
    pub status: u32,
    pub flags: u32,
    pub port: u16,
    pub addressLength: u16,
    pub fallbackHostLength: u16,
    pub deviceNameLength: u16,
    pub shareNameLength: u32,
    pub reserved: u32,
    pub address: [c_char; TLConnectionBrokerAddressBytes as usize],
    pub fallbackHost: [c_char; TLConnectionBrokerFallbackHostBytes as usize],
    pub shareName: [c_char; TLConnectionBrokerShareNameBytes as usize],
    pub trustID: [u8; 16],
    pub shareID: [u8; 16],
    pub deviceName: [c_char; TLConnectionBrokerDeviceNameBytes as usize],
    pub clientGID: [u8; 16],
    pub serverGID: [u8; 16],
    pub readLaneCount: u32,
    pub readLaneSockets: [[c_char; TLConnectionBrokerSocketPathBytes as usize];
        TLConnectionBrokerMaximumReadLanes as usize - 1],
    /// One optional metadata-only sibling. It is not a data lane and owns no
    /// QP.
    pub metadataSocket: [c_char; TLConnectionBrokerSocketPathBytes as usize],
    /// The region an RDMA lane shares with the Agent, which runs the lane's
    /// cells on its link (cells/port.rs): the name of its shared memory
    /// object, a C string, zero padded, its length in bytes, and the ID of
    /// the link. Every RDMA lane's credential has one: the reader refuses
    /// one whose `regionBytes` is zero. A TCP session's credential and the
    /// metadata sibling's never have one, and their name and link ID are
    /// zero.
    pub regionName: [c_char; TLConnectionBrokerRegionNameBytes as usize],
    pub regionBytes: u64,
    pub linkID: [u8; 16],
    /// The session's write lanes: none, or one for each read lane, the
    /// primary among them, in the read lanes' order. Write lane `n` is on
    /// the route of read lane `n`. Only a primary's credential for a
    /// session that writes over RDMA lists any.
    pub writeLaneCount: u32,
    pub writeLaneSockets: [[c_char; TLConnectionBrokerSocketPathBytes as usize];
        TLConnectionBrokerMaximumReadLanes as usize],
}

unsafe extern "C" {
    /// Darwin's inet_pton(3), which libc does not declare.
    fn inet_pton(family: c_int, text: *const c_char, address: *mut c_void) -> c_int;
}

/// A socket path and its resolved form stay shorter than sun_path, the
/// last field of sockaddr_un.
const PATH_BYTES: usize = size_of::<libc::sockaddr_un>() - offset_of!(libc::sockaddr_un, sun_path);
/// Darwin's longest IPv6 address text, with its terminator
/// (`<netinet6/in6.h>`), which the libc crate lacks.
pub(crate) const INET6_ADDRSTRLEN: c_int = 46;
const LANES: usize = TLConnectionBrokerMaximumReadLanes as usize - 1;
/// The write lanes a credential lists at most: one for each read lane.
const WRITERS: usize = TLConnectionBrokerMaximumReadLanes as usize;
const SOCKET_PATH: usize = TLConnectionBrokerSocketPathBytes as usize;
const ADDRESS: usize = TLConnectionBrokerAddressBytes as usize;
const HOST: usize = TLConnectionBrokerFallbackHostBytes as usize;
const DEVICE: usize = TLConnectionBrokerDeviceNameBytes as usize;
const NAME: usize = TLConnectionBrokerShareNameBytes as usize;
const REGION_NAME: usize = TLConnectionBrokerRegionNameBytes as usize;
const RESPONSE: usize = size_of::<TLConnectionBrokerResponseWire>();

/// The two paths a broker request names, as Foundation spells them.
#[repr(C)]
pub struct Paths {
    /// The socket path's fileSystemRepresentation, or null when it has none
    /// or holds a NUL.
    pub socket: *const u8,
    pub socket_length: usize,
    /// The container's `b` directory with symlinks resolved and then
    /// standardized, in UTF-8; null when the container is not a file URL.
    pub root: *const u8,
    pub root_length: usize,
}
impl Paths {
    /// # Safety
    /// Each non-null pointer is readable for its length through `'a`.
    unsafe fn parts<'a>(&self) -> (Option<&'a [u8]>, Option<&'a [u8]>) {
        // SAFETY: the caller's contract.
        unsafe {
            (
                bytes(self.socket, self.socket_length),
                bytes(self.root, self.root_length),
            )
        }
    }
}
/// # Safety
/// A non-null `pointer` is readable for `length` bytes through `'a`.
unsafe fn bytes<'a>(pointer: *const u8, length: usize) -> Option<&'a [u8]> {
    // SAFETY: the caller's contract.
    (!pointer.is_null()).then(|| unsafe { slice::from_raw_parts(pointer, length) })
}

/// A decoded credential. Each string is the response's validated bytes and
/// their length, 0 for a field the credential leaves out: address, host and
/// device are ASCII, the share name and socket paths UTF-8, kept as sent.
#[repr(C)]
pub struct Credential {
    pub address: [u8; ADDRESS],
    pub host: [u8; HOST],
    pub device: [u8; DEVICE],
    pub name: [u8; NAME],
    pub lanes: [[u8; SOCKET_PATH]; LANES],
    pub metadata_socket: [u8; SOCKET_PATH],
    pub trust: [u8; 16],
    pub share: [u8; 16],
    pub client: [u8; 16],
    pub server: [u8; 16],
    /// The region the lane shares with the Agent: the ID of the Agent's
    /// link, the name of the region's shared memory object, terminated and
    /// zero padded, and its length in bytes. All zero for a credential with
    /// no region: a TCP session's, and the metadata sibling's.
    pub link: [u8; 16],
    pub region_name: [u8; REGION_NAME],
    pub region_bytes: u64,
    pub name_length: u32,
    /// The read lanes beside the primary.
    pub lane_count: u32,
    pub address_length: u16,
    pub host_length: u16,
    pub device_length: u16,
    pub lane_lengths: [u16; LANES],
    pub metadata_socket_length: u16,
    pub port: u16,
    pub writable: bool,
    pub tcp: bool,
    /// The session's write lanes: none, or as many as its read lanes, the
    /// primary among them.
    pub writer_count: u32,
    pub writer_lengths: [u16; WRITERS],
    pub writers: [[u8; SOCKET_PATH]; WRITERS],
}

#[repr(C)]
pub struct Outcome {
    /// Owned by the caller only after a successful credential exchange.
    pub descriptor: c_int,
    pub error: c_int,
    /// Static, null when error is 0.
    pub message: *const c_char,
    pub success: bool,
}

core_layout! {
    TLConnectionBrokerRequestWire(TLConnectionBrokerRequestWire): size 24, align 1 {
        magic: 0,
        version: 4,
        connectionID: 8,
    }
    TLConnectionBrokerResumeReportWire(TLConnectionBrokerResumeReportWire): size 28, align 1 {
        magic: 0,
        version: 4,
        connectionID: 8,
        outcome: 24,
    }
    TLConnectionBrokerResponseWire(TLConnectionBrokerResponseWire): size 1440, align 1 {
        magic: 0,
        version: 4,
        status: 8,
        flags: 12,
        port: 16,
        addressLength: 18,
        fallbackHostLength: 20,
        deviceNameLength: 22,
        shareNameLength: 24,
        reserved: 28,
        address: 32,
        fallbackHost: 96,
        shareName: 352,
        trustID: 416,
        shareID: 432,
        deviceName: 448,
        clientGID: 512,
        serverGID: 528,
        readLaneCount: 544,
        readLaneSockets: 548,
        metadataSocket: 860,
        regionName: 964,
        regionBytes: 996,
        linkID: 1004,
        writeLaneCount: 1020,
        writeLaneSockets: 1024,
    }
    RotorFSBrokerPaths(Paths): size 32, align 8 {
        socket: 0,
        socketLength = socket_length: 8,
        root: 16,
        rootLength = root_length: 24,
    }
    RotorFSBrokerCredential(Credential): size 1440, align 8 {
        address: 0,
        host: 64,
        device: 320,
        name: 384,
        lanes: 448,
        metadataSocket = metadata_socket: 760,
        trust: 864,
        share: 880,
        client: 896,
        server: 912,
        link: 928,
        regionName = region_name: 944,
        regionBytes = region_bytes: 976,
        nameLength = name_length: 984,
        laneCount = lane_count: 988,
        addressLength = address_length: 992,
        hostLength = host_length: 994,
        deviceLength = device_length: 996,
        laneLengths = lane_lengths: 998,
        metadataSocketLength = metadata_socket_length: 1004,
        port: 1006,
        writable: 1008,
        tcp: 1009,
        writerCount = writer_count: 1012,
        writerLengths = writer_lengths: 1016,
        writers: 1024,
    }
    RotorFSBrokerResult(Outcome): size 24, align 8 {
        descriptor: 0,
        error: 4,
        message: 8,
        success: 16,
    }
}

fn outcome() -> Outcome {
    Outcome {
        descriptor: -1,
        error: 0,
        message: ptr::null(),
        success: false,
    }
}
fn fail(code: c_int, message: &'static CStr) -> Outcome {
    Outcome {
        error: code,
        message: message.as_ptr(),
        ..outcome()
    }
}
fn posix(code: c_int) -> c_int {
    if code > 0 { code } else { libc::EIO }
}

/// Foundation's isAbsolutePath: a leading tilde counts, and realpath reads such
/// a path against the working directory.
fn absolute(path: &[u8]) -> bool {
    matches!(path.first(), Some(b'/' | b'~'))
}
/// The last component of a path and the one before it, as lastPathComponent
/// and stringByDeletingLastPathComponent name them: runs of slashes and
/// trailing slashes make no components.
fn tail(path: &[u8]) -> (Option<&[u8]>, Option<&[u8]>) {
    let mut parts = path.split(|b| *b == b'/').filter(|part| !part.is_empty());
    (parts.next_back(), parts.next_back())
}
/// A broker session directory's name: six ASCII letters and digits.
fn session_name(name: &[u8]) -> bool {
    name.len() == 6 && name.iter().all(u8::is_ascii_alphanumeric)
}
/// lastPathComponent of a resolved path, which has no runs of slashes and no
/// trailing slash; "/" names itself.
fn last(path: &[u8]) -> &[u8] {
    match path.iter().rposition(|b| *b == b'/') {
        Some(index) if path.len() > 1 => &path[index + 1..],
        _ => path,
    }
}
/// stringByDeletingLastPathComponent of a resolved path.
fn parent(path: &[u8]) -> &[u8] {
    match path.iter().rposition(|b| *b == b'/') {
        Some(0) => b"/",
        Some(index) => &path[..index],
        None => b"",
    }
}
/// stringByStandardizingPath of a resolved path: without its leading /private
/// when the rest still names a file. (Foundation also drops
/// /private/var/automount, a directory macOS does not have and only root could
/// create, so no resolved path starts with it.)
fn standardized(path: &[u8]) -> &[u8] {
    match path.strip_prefix(b"/private") {
        Some(rest) if rest.first() == Some(&b'/') && exists(rest) => rest,
        _ => path,
    }
}
/// Whether stat(2) finds `path`; a path holding a NUL names nothing.
fn exists(path: &[u8]) -> bool {
    rustix::fs::stat(path).is_ok()
}
fn realpath(path: &CStr) -> Option<CString> {
    let mut resolved = [0 as c_char; libc::PATH_MAX as usize];
    // SAFETY: a terminated path and PATH_MAX bytes of output, as realpath needs.
    let result = unsafe { libc::realpath(path.as_ptr(), resolved.as_mut_ptr()) };
    // SAFETY: a successful realpath wrote a terminated path into `resolved`.
    (!result.is_null()).then(|| unsafe { CStr::from_ptr(resolved.as_ptr()) }.to_owned())
}
/// Whether two socket paths name the same socket: each resolved as far as it
/// exists and standardized as Foundation does, then compared byte for byte.
pub(crate) fn same_socket(left: &[u8], right: &[u8]) -> bool {
    let spelled = |path: &[u8]| {
        let resolved = CString::new(path)
            .ok()
            .and_then(|path| realpath(&path))
            .map_or_else(|| path.to_vec(), CString::into_bytes);
        standardized(&resolved).to_vec()
    };
    spelled(left) == spelled(right)
}
/// Whether `path` itself, not what a final symlink names, is a directory with
/// mode 0700 or a socket with mode 0600, and this user's. A path holding a
/// NUL is neither.
fn protected(path: &[u8], directory: bool) -> bool {
    let Ok(status) = rustix::fs::lstat(path) else {
        return false;
    };
    let (kind, mode) = if directory {
        (libc::S_IFDIR, 0o700)
    } else {
        (libc::S_IFSOCK, 0o600)
    };
    status.st_uid == rustix::process::geteuid().as_raw()
        && status.st_mode & libc::S_IFMT == kind
        && status.st_mode & 0o777 == mode
}

/// The socket a broker of this user bound in the container, `<root>/<session>/s`,
/// resolved afresh: the socket path, from its spelling and from what it
/// resolves to, ends in a six-letter session directory and `s`; both forms
/// stay shorter than sun_path; the resolved session directory sits in the
/// container's broker root; and the root and session directory are this
/// user's with mode 0700 and the socket this user's with mode 0600.
///
/// `root` is Foundation's spelling: a file URL decomposes the names in it, and
/// standardizing drops /private where the shorter path exists. The resolved
/// path, which realpath spells with the names as stored, is standardized the
/// same way and compared byte for byte, so a container whose name is stored
/// precomposed refuses every socket.
fn resolve(socket: Option<&[u8]>, root: Option<&[u8]>) -> Option<CString> {
    let (socket, root) = (socket?, root?);
    if !absolute(socket) || socket.len() >= PATH_BYTES {
        return None;
    }
    let (Some([b's']), Some(session)) = tail(socket) else {
        return None;
    };
    if !session_name(session) {
        return None;
    }
    let resolved = realpath(&CString::new(socket).ok()?)?;
    let bytes = resolved.to_bytes();
    if std::str::from_utf8(bytes).is_err() || bytes.len() >= PATH_BYTES {
        return None;
    }
    let standardized = standardized(bytes);
    let directory = parent(standardized);
    (last(standardized) == b"s"
        && last(directory) == session
        && parent(directory) == root
        && protected(root, true)
        && protected(directory, true)
        && protected(bytes, false))
    .then_some(resolved)
}

/// Whether the peer is this user's process `expected`.
fn peer(fd: c_int, expected: c_int) -> bool {
    let (mut uid, mut gid, mut pid) = (0, 0, 0);
    let mut length = size_of::<c_int>() as libc::socklen_t;
    // SAFETY: a live descriptor and exclusive outputs, used synchronously.
    unsafe {
        libc::getpeereid(fd, &mut uid, &mut gid) == 0
            && uid == rustix::process::geteuid().as_raw()
            && libc::getsockopt(
                fd,
                libc::SOL_LOCAL,
                libc::LOCAL_PEERPID,
                (&raw mut pid).cast(),
                &mut length,
            ) == 0
            && length == size_of::<c_int>() as libc::socklen_t
            && pid == expected
    }
}
/// Close-on-exec, no SIGPIPE, and the send and receive timeouts, in that
/// order, each as the errno of its failure: fcntl(F_SETFD), then setsockopt
/// of SO_NOSIGPIPE, SO_RCVTIMEO and SO_SNDTIMEO, the timeouts as whole
/// seconds. Once the socket connects it is non-blocking (`connect`), so reads
/// and writes wait in poll(2) for the same time instead (control.rs), and the
/// timeouts bound only a blocking call, which none of them makes.
fn protect(fd: BorrowedFd<'_>) -> Result<(), c_int> {
    let timeout = Some(Duration::from_secs(
        crate::control::SOCKET_TIMEOUT_SECONDS as u64,
    ));
    rustix::io::fcntl_setfd(fd, FdFlags::CLOEXEC)
        .and_then(|()| sockopt::set_socket_nosigpipe(fd, true))
        .and_then(|()| sockopt::set_socket_timeout(fd, Timeout::Recv, timeout))
        .and_then(|()| sockopt::set_socket_timeout(fd, Timeout::Send, timeout))
        .map_err(|error| error.raw_os_error())
}
fn connect(socket: Option<&[u8]>, root: Option<&[u8]>, pid: c_int) -> Result<OwnedFd, Outcome> {
    let resolved = resolve(socket, root);
    let Some(resolved) = resolved.filter(|_| pid > 0) else {
        return Err(fail(libc::EINVAL, c"invalid broker resource"));
    };
    // The owned descriptor closes on every failure below.
    let socket = rustix::net::socket(AddressFamily::UNIX, SocketType::STREAM, None)
        .map_err(|error| fail(posix(error.raw_os_error()), c"broker socket failed"))?;
    protect(socket.as_fd()).map_err(|code| fail(posix(code), c"broker socket failed"))?;
    // Larger buffers each way, before any byte moves. A size the kernel
    // refuses keeps its default and refuses nothing (control.rs).
    enlarge_buffers(socket.as_fd());
    // The resolved path is shorter than sun_path, so the address holds it
    // and its terminator, and its length counts both.
    let unavailable = |error: rustix::io::Errno| {
        fail(
            posix(error.raw_os_error()),
            c"foreground credential broker is unavailable",
        )
    };
    let address = SocketAddrUnix::new(resolved.as_c_str()).map_err(unavailable)?;
    rustix::net::connect(&socket, &address).map_err(unavailable)?;
    if !peer(socket.as_raw_fd(), pid) {
        return Err(fail(
            libc::EPERM,
            c"foreground credential broker identity mismatch",
        ));
    }
    // The socket was blocking only for connect(2), which completes at once
    // on a Unix socket. From here on every send and recv, here and on the
    // control channel the socket becomes, answers at once, and every wait
    // is a poll(2) (control.rs).
    set_nonblocking(socket.as_fd()).map_err(|code| fail(posix(code), c"broker socket failed"))?;
    Ok(socket)
}
/// Moves all of `bytes` through `fd`, retrying interrupted calls. A read
/// waits in poll(2) for bytes and a write for room, never in read(2) or
/// send(2) (control.rs), each for at most the socket's timeout, whose expiry
/// is EAGAIN. A read that meets end of file is ECONNRESET; a call that moves
/// nothing else, or claims more than it was offered, is its errno or EIO.
fn transfer(fd: BorrowedFd<'_>, bytes: &mut [u8], write: bool) -> Result<(), c_int> {
    let wait = Wait::Idle;
    let mut done = 0;
    // The last call moved fewer bytes than it asked for or offered, so the
    // next one waits in poll first (control::receive, control::transmit).
    let mut short = false;
    while done < bytes.len() {
        let rest = &mut bytes[done..];
        let length = rest.len();
        let moved = if write {
            transmit(fd, rest, wait, short)
        } else {
            // SAFETY: `rest` is exclusively borrowed, so it can be read into
            // for its whole length.
            unsafe { receive(fd, rest.as_mut_ptr(), length, wait, short) }
        };
        let count = moved.map_err(posix)?;
        if count == 0 {
            return Err(if write { libc::EIO } else { libc::ECONNRESET });
        }
        if count > length {
            return Err(libc::EIO);
        }
        short = count < length;
        done += count;
    }
    Ok(())
}

/// Bytes that are ASCII and hold no NUL.
fn ascii(bytes: &[u8]) -> bool {
    bytes.iter().all(|b| (1..0x80).contains(b))
}
/// A path the decoder accepts for a lane or the metadata sibling: it starts
/// with a slash.
fn rooted(path: &[u8]) -> bool {
    path.first() == Some(&b'/')
}
fn parse_ip(bytes: &[u8], family: c_int, address: &mut [u8; 16]) -> bool {
    let mut text = [0u8; ADDRESS];
    if bytes.len() >= text.len() {
        return false;
    }
    text[..bytes.len()].copy_from_slice(bytes);
    // SAFETY: a terminated text and 16 writable bytes, enough for either family.
    unsafe { inet_pton(family, text.as_ptr().cast(), address.as_mut_ptr().cast()) == 1 }
}
fn address_valid(bytes: &[u8]) -> bool {
    if bytes.len() >= ADDRESS {
        return false;
    }
    let mut address = [0u8; 16];
    if parse_ip(bytes, libc::AF_INET, &mut address) {
        return true;
    }
    let Some(split) = bytes.iter().position(|&b| b == b'%') else {
        return false;
    };
    let (host, scope) = (&bytes[..split], &bytes[split + 1..]);
    !host.is_empty()
        && host.len() < INET6_ADDRSTRLEN as usize
        && scope.len() < libc::IFNAMSIZ
        && scope.first().is_some_and(u8::is_ascii_lowercase)
        && scope
            .iter()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'_')
        && parse_ip(host, libc::AF_INET6, &mut address)
        && address[0] == 0xfe
        && address[1] & 0xc0 == 0x80
}
fn host_valid(bytes: &[u8]) -> bool {
    if bytes.contains(&b'%') {
        return address_valid(bytes);
    }
    !bytes.is_empty()
        && bytes.len() <= 253
        && !bytes.windows(2).any(|w| w == b"..")
        && bytes.first().is_some_and(u8::is_ascii_alphanumeric)
        && bytes.last().is_some_and(u8::is_ascii_alphanumeric)
        && bytes
            .iter()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'.' || *b == b'-')
}
/// `bytes` at the start of a zeroed field of `N` bytes.
fn padded<const N: usize>(bytes: &[u8]) -> [u8; N] {
    let mut field = [0; N];
    field[..bytes.len()].copy_from_slice(bytes);
    field
}
fn decode(wire: &[u8; RESPONSE]) -> Result<Credential, Outcome> {
    let status = u32_at(wire, 8);
    let flags = u32_at(wire, 12);
    let tcp = flags & TLConnectionBrokerFlagInitialTCP as u32 != 0;
    let address_len = u16_at(wire, 18) as usize;
    let host_len = u16_at(wire, 20) as usize;
    let device_len = u16_at(wire, 22) as usize;
    let name_len = u32_at(wire, 24) as usize;
    let client = field(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, clientGID) as u64,
        16,
    );
    let server = field(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, serverGID) as u64,
        16,
    );
    let cz = client.iter().all(|&v| v == 0);
    let sz = server.iter().all(|&v| v == 0);
    if u32_at(wire, 0) as u64 != TLConnectionBrokerResponseMagic as u64
        || u32_at(wire, 4) as u64 != TLConnectionBrokerProtocolVersion as u64
        || status != 0
        || u16_at(wire, 16) == 0
        || flags & !((TLConnectionBrokerFlagReadWrite | TLConnectionBrokerFlagInitialTCP) as u32)
            != 0
        || u32_at(wire, 28) != 0
        || address_len >= ADDRESS
        || host_len >= HOST
        || device_len >= DEVICE
        || name_len == 0
        || name_len > NAME
        || (address_len == 0) != (device_len == 0)
        || (!tcp && (address_len == 0 || host_len != 0 || cz || sz))
        || (tcp && (host_len == 0 || address_len != 0 || !cz || !sz))
    {
        return Err(if status == 0 {
            fail(libc::EPROTO, c"invalid credential response")
        } else {
            fail(status as c_int, c"credential request was rejected")
        });
    }
    let address = field(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, address) as u64,
        address_len,
    );
    let host = field(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, fallbackHost) as u64,
        host_len,
    );
    let device = field(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, deviceName) as u64,
        device_len,
    );
    let name = field(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, shareName) as u64,
        name_len,
    );
    let trust = field(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, trustID) as u64,
        16,
    );
    let share = field(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, shareID) as u64,
        16,
    );
    if (address_len > 0 && !(ascii(address) && address_valid(address)))
        || (host_len > 0 && !(ascii(host) && host_valid(host)))
        || !device
            .iter()
            .all(|b| b.is_ascii_alphanumeric() || *b == b'_')
        || std::str::from_utf8(name).is_err()
        || trust.iter().all(|&v| v == 0)
        || share.iter().all(|&v| v == 0)
    {
        return Err(fail(libc::EPROTO, c"unsafe credential response"));
    }
    let count = u32_at(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, readLaneCount),
    );
    if count == 0 || count > TLConnectionBrokerMaximumReadLanes as u32 || (count > 1 && tcp) {
        return Err(fail(libc::EPROTO, c"invalid read lane count"));
    }
    let siblings = (count - 1) as usize;
    let mut lanes = [[0; SOCKET_PATH]; LANES];
    let mut lane_lengths = [0; LANES];
    for index in 0..LANES {
        let path = field(
            wire,
            offset_of!(TLConnectionBrokerResponseWire, readLaneSockets) as u64
                + index as u64 * TLConnectionBrokerSocketPathBytes as u64,
            SOCKET_PATH,
        );
        let length = path.iter().position(|&b| b == 0).unwrap_or(path.len());
        if length == path.len()
            || if index < siblings {
                length == 0
            } else {
                length != 0
            }
        {
            return Err(fail(libc::EPROTO, c"invalid read lane path"));
        }
        if path[length..].iter().any(|&b| b != 0) {
            return Err(fail(libc::EPROTO, c"nonzero read lane padding"));
        }
        if index < siblings {
            let value = &path[..length];
            if std::str::from_utf8(value).is_err()
                || !rooted(value)
                || lanes[..index]
                    .iter()
                    .zip(&lane_lengths)
                    .any(|(lane, &size)| &lane[..size as usize] == value)
            {
                return Err(fail(libc::EPROTO, c"unsafe read lane path"));
            }
            lanes[index] = padded(value);
            lane_lengths[index] = length as u16;
        }
    }
    let metadata_path = field(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, metadataSocket) as u64,
        SOCKET_PATH,
    );
    let metadata_length = metadata_path
        .iter()
        .position(|&b| b == 0)
        .unwrap_or(metadata_path.len());
    if metadata_length == metadata_path.len()
        || metadata_path[metadata_length..].iter().any(|&b| b != 0)
        || (tcp && metadata_length != 0)
    {
        return Err(fail(libc::EPROTO, c"invalid metadata control path"));
    }
    let metadata = &metadata_path[..metadata_length];
    if metadata_length != 0
        && (std::str::from_utf8(metadata).is_err()
            || !rooted(metadata)
            || lanes[..siblings]
                .iter()
                .zip(&lane_lengths)
                .any(|(lane, &size)| &lane[..size as usize] == metadata))
    {
        return Err(fail(libc::EPROTO, c"unsafe metadata control path"));
    }
    // The write lanes: none, or one for each read lane of a session that
    // writes over RDMA, at paths that are no other member's.
    let writable = flags & TLConnectionBrokerFlagReadWrite as u32 != 0;
    let writer_count = u32_at(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, writeLaneCount),
    );
    if writer_count != 0 && (writer_count != count || tcp || !writable) {
        return Err(fail(libc::EPROTO, c"invalid write lane count"));
    }
    let mut writers = [[0; SOCKET_PATH]; WRITERS];
    let mut writer_lengths = [0; WRITERS];
    for index in 0..WRITERS {
        let path = field(
            wire,
            offset_of!(TLConnectionBrokerResponseWire, writeLaneSockets) as u64
                + index as u64 * TLConnectionBrokerSocketPathBytes as u64,
            SOCKET_PATH,
        );
        let length = path.iter().position(|&b| b == 0).unwrap_or(path.len());
        let listed = index < writer_count as usize;
        if length == path.len() || listed == (length == 0) {
            return Err(fail(libc::EPROTO, c"invalid write lane path"));
        }
        if path[length..].iter().any(|&b| b != 0) {
            return Err(fail(libc::EPROTO, c"nonzero write lane padding"));
        }
        if listed {
            let value = &path[..length];
            let taken = lanes[..siblings]
                .iter()
                .zip(&lane_lengths)
                .chain(writers[..index].iter().zip(&writer_lengths))
                .any(|(lane, &size)| &lane[..size as usize] == value);
            if std::str::from_utf8(value).is_err() || !rooted(value) || taken || value == metadata {
                return Err(fail(libc::EPROTO, c"unsafe write lane path"));
            }
            writers[index] = padded(value);
            writer_lengths[index] = length as u16;
        }
    }
    let (link, region_name, region_bytes) = region(wire, tcp)?;
    Ok(Credential {
        address: padded(address),
        host: padded(host),
        device: padded(device),
        name: padded(name),
        lanes,
        metadata_socket: padded(metadata),
        trust: trust.try_into().unwrap(),
        share: share.try_into().unwrap(),
        client: client.try_into().unwrap(),
        server: server.try_into().unwrap(),
        link,
        region_name,
        region_bytes,
        name_length: name_len as u32,
        lane_count: siblings as u32,
        address_length: address_len as u16,
        host_length: host_len as u16,
        device_length: device_len as u16,
        lane_lengths,
        metadata_socket_length: metadata_length as u16,
        port: u16_at(wire, 16),
        writable,
        tcp,
        writer_count,
        writer_lengths,
        writers,
    })
}
/// The region a credential names: the link's ID, the region's name and its
/// length in bytes, all zero for a credential with none. A region has a
/// length, a name that is a terminated C string with zero padding, and a
/// link ID that is not zero; a credential for TCP has none; and a
/// credential with no region carries zeros for its name and its link ID.
fn region(wire: &[u8; RESPONSE], tcp: bool) -> Result<([u8; 16], [u8; REGION_NAME], u64), Outcome> {
    let name = field(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, regionName) as u64,
        REGION_NAME,
    );
    let bytes = u64_at(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, regionBytes),
    );
    let link = field(
        wire,
        offset_of!(TLConnectionBrokerResponseWire, linkID) as u64,
        16,
    );
    let length = name.iter().position(|&b| b == 0).unwrap_or(name.len());
    let unnamed = name.iter().all(|&b| b == 0);
    let unlinked = link.iter().all(|&b| b == 0);
    let valid = if bytes == 0 {
        unnamed && unlinked
    } else {
        !tcp && length != 0
            && length != name.len()
            && name[length..].iter().all(|&b| b == 0)
            && !unlinked
            && usize::try_from(bytes).is_ok()
    };
    if !valid {
        return Err(fail(libc::EPROTO, c"invalid shared region"));
    }
    Ok((link.try_into().unwrap(), name.try_into().unwrap(), bytes))
}
fn field(wire: &[u8], offset: u64, length: usize) -> &[u8] {
    &wire[offset as usize..offset as usize + length]
}

/// One request on a fresh connection to the broker: a credential (operation 0,
/// `argument` the access intent 0, 1 or 2), a terminal-session report (1) or a
/// resume report (3, `argument` the outcome). A credential comes back with the
/// connection it arrived on; the connection closes on every other path.
fn exchange(
    socket: Option<&[u8]>,
    root: Option<&[u8]>,
    pid: c_int,
    id: &[u8; 16],
    operation: u32,
    argument: u32,
) -> Result<Option<(Credential, OwnedFd)>, Outcome> {
    let magic = match operation {
        0 => match argument {
            0 => TLConnectionBrokerRequestMagic as u32,
            1 => TLConnectionBrokerReadOnlyIntentMagic as u32,
            2 => TLConnectionBrokerReadWriteIntentMagic as u32,
            _ => return Err(fail(libc::EINVAL, c"invalid mounted access intent")),
        },
        1 => TLConnectionBrokerTerminalMagic as u32,
        3 => TLConnectionBrokerResumeReportMagic as u32,
        _ => return Err(fail(libc::EINVAL, c"invalid broker operation")),
    };
    let socket = connect(socket, root, pid)?;
    let fd = socket.as_fd();
    let mut request = [0u8; 28];
    put_u32(&mut request, 0, magic);
    put_u32(&mut request, 4, TLConnectionBrokerProtocolVersion as u32);
    request[8..24].copy_from_slice(id);
    if operation == 3 {
        put_u32(&mut request, 24, argument);
    }
    let message = match operation {
        0 => c"credential exchange failed",
        1 => c"terminal session report failed",
        _ => c"resume report failed",
    };
    let length = if operation == 3 { 28 } else { 24 };
    transfer(fd, &mut request[..length], true).map_err(|code| fail(code, message))?;
    if operation != 0 {
        return Ok(None);
    }
    let mut response = [0u8; RESPONSE];
    transfer(fd, &mut response, false).map_err(|code| fail(code, message))?;
    Ok(Some((decode(&response)?, socket)))
}

/// The handover notice request (operation 4) on a fresh connection, which
/// comes back open: the broker answers it only when it hands the volume over.
fn notice(
    socket: Option<&[u8]>,
    root: Option<&[u8]>,
    pid: c_int,
    id: &[u8; 16],
) -> Result<OwnedFd, Outcome> {
    let socket = connect(socket, root, pid)?;
    let mut request = [0u8; 24];
    put_u32(
        &mut request,
        0,
        TLConnectionBrokerHandoverNoticeMagic as u32,
    );
    put_u32(&mut request, 4, TLConnectionBrokerProtocolVersion as u32);
    request[8..24].copy_from_slice(id);
    transfer(socket.as_fd(), &mut request, true)
        .map_err(|code| fail(code, c"handover notice request failed"))?;
    Ok(socket)
}

/// Whether `paths` names a socket a broker of this user bound in the container.
///
/// # Safety
/// `paths` and the bytes it points to are readable for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSBrokerValid(paths: *const Paths) -> bool {
    // SAFETY: the caller's contract.
    let (socket, root) = unsafe { (*paths).parts() };
    resolve(socket, root).is_some()
}
/// Runs one `exchange` against the socket `paths` names, whose peer must be
/// this user's process `pid`. A successful credential request writes
/// `credential` and returns the connection's descriptor.
///
/// # Safety
/// `paths` and its bytes and the 16 bytes at `id` are readable for the call;
/// `credential` is writable for one credential when `operation` is 0.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSBrokerExchange(
    paths: *const Paths,
    pid: c_int,
    id: *const u8,
    operation: u32,
    argument: u32,
    credential: *mut Credential,
) -> Outcome {
    // SAFETY: the caller's contract.
    let ((socket, root), id) = unsafe { ((*paths).parts(), &*id.cast::<[u8; 16]>()) };
    match exchange(socket, root, pid, id, operation, argument) {
        Err(failure) => failure,
        Ok(None) => Outcome {
            success: true,
            ..outcome()
        },
        Ok(Some((value, socket))) => {
            // SAFETY: a credential request's writable output, per the contract.
            unsafe { credential.write(value) };
            Outcome {
                descriptor: socket.into_raw_fd(),
                success: true,
                ..outcome()
            }
        }
    }
}

impl Credential {
    pub(crate) fn name(&self) -> &[u8] {
        &self.name[..self.name_length as usize]
    }
    pub(crate) fn device(&self) -> &[u8] {
        &self.device[..self.device_length as usize]
    }
    /// The sockets of the read lanes beside the primary, as sent.
    pub(crate) fn lanes(&self) -> impl Iterator<Item = &[u8]> {
        self.lanes
            .iter()
            .zip(self.lane_lengths)
            .take(self.lane_count as usize)
            .map(|(lane, length)| &lane[..length as usize])
    }
    pub(crate) fn metadata(&self) -> &[u8] {
        &self.metadata_socket[..self.metadata_socket_length as usize]
    }
    /// The sockets of the session's write lanes, in the read lanes' order,
    /// as sent: none, or one for each read lane.
    pub(crate) fn writers(&self) -> impl Iterator<Item = &[u8]> {
        self.writers
            .iter()
            .zip(self.writer_lengths)
            .take(self.writer_count as usize)
            .map(|(lane, length)| &lane[..length as usize])
    }
    /// Whether the credential names a region its lane shares with the
    /// Agent.
    pub(crate) fn shared(&self) -> bool {
        self.region_bytes != 0
    }
}

/// A credential and the connection it arrived on, which carries the share's
/// control channel from here on; a broker's grant always has one.
pub(crate) struct Grant {
    pub(crate) value: Box<Credential>,
    pub(crate) control: Option<OwnedFd>,
}

/// What a reader's broker requests name: the connection, the broker's socket
/// path and process, and the container's broker root, each as Foundation
/// spells it (Paths).
pub(crate) struct Client {
    pub(crate) connection: [u8; 16],
    pub(crate) socket: Option<Vec<u8>>,
    pub(crate) root: Option<Vec<u8>>,
    pub(crate) pid: c_int,
}
/// Why an exchange failed: its errno and static text.
pub(crate) type Refusal = (c_int, &'static CStr);
fn refusal(outcome: Outcome) -> Refusal {
    // SAFETY: every failed outcome names a static message.
    (outcome.error, unsafe { CStr::from_ptr(outcome.message) })
}
impl Client {
    /// A credential from the broker socket `socket`, the client's own when
    /// None, for access `intent` (0 new mount, 1 read-only, 2 read-write).
    pub(crate) fn credential(&self, socket: Option<&[u8]>, intent: u32) -> Result<Grant, Refusal> {
        let socket = socket.or(self.socket.as_deref());
        match exchange(
            socket,
            self.root.as_deref(),
            self.pid,
            &self.connection,
            0,
            intent,
        ) {
            Ok(Some((value, control))) => Ok(Grant {
                value: Box::new(value),
                control: Some(control),
            }),
            Ok(None) => unreachable!("a credential exchange returns its credential"),
            Err(outcome) => Err(refusal(outcome)),
        }
    }
    /// Tells the broker that the session ended for good.
    pub(crate) fn terminal(&self) -> Result<(), Refusal> {
        self.report(1, 0)
    }
    /// Answers the resume the broker handed over with `outcome`.
    pub(crate) fn outcome(&self, outcome: u32) -> Result<(), Refusal> {
        self.report(3, outcome)
    }
    /// Asks the broker to tell this volume when its session hands it over
    /// to a new route, on the connection this returns.
    pub(crate) fn notice(&self) -> Result<OwnedFd, Refusal> {
        notice(
            self.socket.as_deref(),
            self.root.as_deref(),
            self.pid,
            &self.connection,
        )
        .map_err(refusal)
    }
    fn report(&self, operation: u32, argument: u32) -> Result<(), Refusal> {
        exchange(
            self.socket.as_deref(),
            self.root.as_deref(),
            self.pid,
            &self.connection,
            operation,
            argument,
        )
        .map(drop)
        .map_err(refusal)
    }
}

#[cfg(test)]
#[path = "broker_tests.rs"]
mod tests;
