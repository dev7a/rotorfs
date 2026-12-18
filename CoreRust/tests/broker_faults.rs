//! The broker client under platform faults and against a peer in another
//! process: failed socket protections and their order, buffer sizes the
//! kernel refuses, which refuse nothing, a refused connect, a
//! broker that is not this user's or not the process named, a socket that
//! cannot be made non-blocking, interrupted, short, empty, overlong and
//! timed-out transfers, the descriptor limit, the path connect is given,
//! another owner on the root, session directory or socket, and a path read
//! against the working directory. This binary defines fcntl, setsockopt,
//! connect, getpeereid, getsockopt, recv, send, poll and lstat itself, so the
//! static linker binds every call in it to these definitions; each forwards
//! to libSystem's function through dlsym(RTLD_NEXT) and, while a case selects
//! a fault, fails the call or alters its result. It forks, sets the
//! descriptor limit and changes the working directory, so it runs alone in
//! its own single-threaded process. The broker module, the big-endian helpers
//! it reads and writes records with, and the control module whose socket
//! timeout, read and write it uses, are compiled in from their sources, so the
//! library carries no test entry point.
use errno::{Errno, errno, set_errno};
use std::{
    cell::{Cell, RefCell},
    ffi::{CStr, OsStr},
    fs,
    io::{Read, Write},
    mem::{MaybeUninit, offset_of},
    os::{
        fd::{AsRawFd, FromRawFd, OwnedFd, RawFd},
        unix::{
            ffi::{OsStrExt, OsStringExt},
            fs::{PermissionsExt, symlink},
            net::{UnixListener, UnixStream},
        },
    },
    path::PathBuf,
};

use libc::{c_int, c_void};

#[macro_use]
#[path = "../src/header.rs"]
mod header;
#[macro_use]
#[path = "../src/layout.rs"]
mod layout;
#[allow(dead_code, unused_imports)]
#[path = "../src/big_endian.rs"]
mod big_endian;
#[allow(dead_code, unused_imports)]
#[path = "../src/broker.rs"]
mod broker;
#[allow(dead_code)]
#[path = "../src/control.rs"]
mod control;
// The broker's unit tests come in with its source, and their properties
// expand through this module, though only the library's tests run them.
#[allow(dead_code)]
#[path = "../src/property.rs"]
mod property;
use big_endian::put_u32;
use broker::{Credential, Outcome, Paths, RotorFSBrokerExchange, RotorFSBrokerValid};

#[derive(Clone, Copy, PartialEq)]
enum Fault {
    None,
    /// fcntl(F_SETFD) fails with ENOPROTOOPT.
    CloseOnExec,
    /// setsockopt of this option fails with ENOPROTOOPT.
    Option(c_int),
    /// setsockopt of SO_SNDBUF and of SO_RCVBUF each fail with ENOBUFS, as
    /// the kernel refuses a size past its limit (kern.ipc.maxsockbuf).
    Sizes,
    /// getpeereid fails with EIO.
    PeerUid,
    /// getpeereid reports another user.
    OtherUser,
    /// getsockopt(LOCAL_PEERPID) fails with ENOPROTOOPT.
    PeerPid,
    /// getsockopt(LOCAL_PEERPID) reports another process.
    OtherProcess,
    /// getsockopt(LOCAL_PEERPID) reports a one-byte value.
    ShortPid,
    /// connect to the broker socket fails with ECONNREFUSED.
    Connect,
    /// fcntl(F_SETFL) of the connected broker socket fails with EINVAL.
    Nonblock,
    /// The broker socket's transfers are served here: every seventh call is
    /// interrupted, a send takes at most 5 bytes and a read gives at most 7.
    Chunked,
    /// A send fails with ENOSPC.
    WriteError,
    /// A send moves nothing.
    WriteNothing,
    /// A send claims one byte more than it was offered.
    WriteOver,
    /// A read meets end of file.
    ReadEnd,
    /// A read fails with EIO.
    ReadError,
    /// A read claims one byte more than it was offered.
    ReadOver,
    /// The first send finds no room and its wait runs out, as when the
    /// broker reads nothing for the socket timeout.
    WriteTimeout,
    /// The first read finds nothing and its wait runs out, as when the
    /// broker stays silent for the socket timeout.
    ReadTimeout,
    /// lstat of `owner` reports another user.
    Owner,
    /// A peer in another process serves the broker socket, and each poll of
    /// it waits without a timeout: only the peer's answer or its end ends
    /// the wait, however long the peer takes.
    Untimed,
}
/// The fault a case selects and what the overrides observed. Each field has a
/// constant initializer, so an override can read it from any call, and no
/// borrow is held across one.
struct Injection {
    fault: Cell<Fault>,
    /// The resolved path of the broker socket, which connect watches for.
    target: RefCell<Vec<u8>>,
    /// The path the last AF_UNIX connect was given.
    connected: RefCell<Vec<u8>>,
    /// The descriptor connect saw for the target, or that a protection fault failed.
    captured: Cell<RawFd>,
    /// Protections applied to `captured` before connect, as connect counted them.
    protections: Cell<usize>,
    /// Protection and size calls seen since the case began, in order:
    /// F_SETFD for fcntl, the option's name for setsockopt.
    protecting: RefCell<Vec<c_int>>,
    /// Whether the descriptor was close-on-exec when it connected.
    cloexec: Cell<bool>,
    /// Whether the descriptor was blocking when it connected.
    blocking: Cell<bool>,
    peer_checks: Cell<u32>,
    transfers: Cell<u32>,
    /// The flags of the broker socket's first send, and whether the socket
    /// was non-blocking then.
    sending: Cell<Option<(c_int, bool)>>,
    sent: RefCell<Vec<u8>>,
    response: RefCell<Vec<u8>>,
    served: Cell<usize>,
    /// Whether a timeout fault has failed its one call.
    expired: Cell<bool>,
    /// The timeout of the last poll of the broker socket while a case
    /// serves a response, in milliseconds.
    waited: Cell<Option<c_int>>,
    owner: RefCell<Vec<u8>>,
}
thread_local! {
    static INJECTION: Injection = const {
        Injection {
            fault: Cell::new(Fault::None),
            target: RefCell::new(Vec::new()),
            connected: RefCell::new(Vec::new()),
            captured: Cell::new(-1),
            protections: Cell::new(0),
            protecting: RefCell::new(Vec::new()),
            cloexec: Cell::new(false),
            blocking: Cell::new(false),
            peer_checks: Cell::new(0),
            transfers: Cell::new(0),
            sending: Cell::new(None),
            sent: RefCell::new(Vec::new()),
            response: RefCell::new(Vec::new()),
            served: Cell::new(0),
            expired: Cell::new(false),
            waited: Cell::new(None),
            owner: RefCell::new(Vec::new()),
        }
    };
}
fn reset(fault: Fault) {
    INJECTION.with(|i| {
        i.fault.set(fault);
        i.connected.borrow_mut().clear();
        i.captured.set(-1);
        i.protections.set(0);
        i.protecting.borrow_mut().clear();
        i.cloexec.set(false);
        i.blocking.set(false);
        i.peer_checks.set(0);
        i.transfers.set(0);
        i.sending.set(None);
        i.sent.borrow_mut().clear();
        i.response.borrow_mut().clear();
        i.served.set(0);
        i.expired.set(false);
        i.waited.set(None);
    });
}
fn fault() -> Fault {
    INJECTION.with(|i| i.fault.get())
}
fn captured() -> RawFd {
    INJECTION.with(|i| i.captured.get())
}
fn broker_socket(fd: c_int) -> bool {
    fd >= 0 && fd == captured()
}
/// libSystem's definition of a function this binary overrides.
fn system(name: &CStr) -> *mut c_void {
    // SAFETY: a terminated symbol name; RTLD_NEXT searches the images loaded
    // after this one, where libSystem defines it.
    let function = unsafe { libc::dlsym(libc::RTLD_NEXT, name.as_ptr()) };
    assert!(!function.is_null(), "{name:?} is not in libSystem");
    function
}

/// Darwin's fcntl, with the CloseOnExec and Nonblock faults. fcntl is
/// variadic, and arm64 Darwin passes a variadic argument on the stack: this
/// definition names six register parameters it ignores, so its ninth
/// parameter is that first stack slot, which it hands on whole.
///
/// # Safety
/// fcntl's contract.
#[cfg(target_arch = "aarch64")]
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
unsafe extern "C" fn fcntl(
    fd: c_int,
    command: c_int,
    _: usize,
    _: usize,
    _: usize,
    _: usize,
    _: usize,
    _: usize,
    argument: usize,
) -> c_int {
    if command == libc::F_SETFD {
        INJECTION.with(|i| i.protecting.borrow_mut().push(command));
        if fault() == Fault::CloseOnExec {
            INJECTION.with(|i| i.captured.set(fd));
            set_errno(Errno(libc::ENOPROTOOPT));
            return -1;
        }
    }
    if command == libc::F_SETFL && broker_socket(fd) && fault() == Fault::Nonblock {
        set_errno(Errno(libc::EINVAL));
        return -1;
    }
    // SAFETY: libSystem's fcntl has this signature.
    let real: unsafe extern "C" fn(c_int, c_int, ...) -> c_int =
        unsafe { std::mem::transmute(system(c"fcntl")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(fd, command, argument) }
}
/// The buffer sizes the broker client asks for, after its protections.
const SIZES: [c_int; 2] = [libc::SO_SNDBUF, libc::SO_RCVBUF];
/// Darwin's setsockopt, with the Option and Sizes faults.
///
/// # Safety
/// setsockopt's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn setsockopt(
    fd: c_int,
    level: c_int,
    name: c_int,
    value: *const c_void,
    length: libc::socklen_t,
) -> c_int {
    let protection = [libc::SO_NOSIGPIPE, libc::SO_RCVTIMEO, libc::SO_SNDTIMEO].contains(&name);
    if level == libc::SOL_SOCKET && (protection || SIZES.contains(&name)) {
        INJECTION.with(|i| i.protecting.borrow_mut().push(name));
        let refused = match fault() {
            Fault::Option(option) if option == name => Some(libc::ENOPROTOOPT),
            Fault::Sizes if SIZES.contains(&name) => Some(libc::ENOBUFS),
            _ => None,
        };
        if let Some(error) = refused {
            INJECTION.with(|i| i.captured.set(fd));
            set_errno(Errno(error));
            return -1;
        }
    }
    // SAFETY: libSystem's setsockopt has this signature.
    let real: unsafe extern "C" fn(c_int, c_int, c_int, *const c_void, libc::socklen_t) -> c_int =
        unsafe { std::mem::transmute(system(c"setsockopt")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(fd, level, name, value, length) }
}
/// Darwin's connect, with the Connect fault. It notes the path it is given,
/// and the descriptor that reaches the broker socket, how many protections
/// were applied before it and whether it was close-on-exec and blocking.
///
/// # Safety
/// connect's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn connect(
    fd: c_int,
    address: *const libc::sockaddr,
    length: libc::socklen_t,
) -> c_int {
    // SAFETY: the caller's address is readable for `length` bytes.
    let family = unsafe { (*address).sa_family };
    if family == libc::AF_UNIX as libc::sa_family_t {
        // SAFETY: an AF_UNIX address is a sockaddr_un.
        let path = unsafe { &(*address.cast::<libc::sockaddr_un>()).sun_path };
        // SAFETY: the broker terminates sun_path.
        let path = unsafe { CStr::from_ptr(path.as_ptr()) }.to_bytes();
        INJECTION.with(|i| *i.connected.borrow_mut() = path.to_vec());
        if INJECTION.with(|i| *i.target.borrow() == path) {
            // SAFETY: a scalar query of the caller's descriptor.
            let flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
            // SAFETY: as above.
            let status = unsafe { libc::fcntl(fd, libc::F_GETFL) };
            let blocking = status >= 0 && status & libc::O_NONBLOCK == 0;
            INJECTION.with(|i| {
                i.captured.set(fd);
                i.protections.set(i.protecting.borrow().len());
                i.cloexec.set(flags >= 0 && flags & libc::FD_CLOEXEC != 0);
                i.blocking.set(blocking);
            });
            if fault() == Fault::Connect {
                set_errno(Errno(libc::ECONNREFUSED));
                return -1;
            }
        }
    }
    // SAFETY: libSystem's connect has this signature.
    let real: unsafe extern "C" fn(c_int, *const libc::sockaddr, libc::socklen_t) -> c_int =
        unsafe { std::mem::transmute(system(c"connect")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(fd, address, length) }
}
/// Darwin's getpeereid, with the PeerUid and OtherUser faults.
///
/// # Safety
/// getpeereid's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn getpeereid(fd: c_int, uid: *mut libc::uid_t, gid: *mut libc::gid_t) -> c_int {
    if broker_socket(fd) {
        INJECTION.with(|i| i.peer_checks.set(i.peer_checks.get() + 1));
        if fault() == Fault::PeerUid {
            set_errno(Errno(libc::EIO));
            return -1;
        }
    }
    // SAFETY: libSystem's getpeereid has this signature.
    let real: unsafe extern "C" fn(c_int, *mut libc::uid_t, *mut libc::gid_t) -> c_int =
        unsafe { std::mem::transmute(system(c"getpeereid")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    let status = unsafe { real(fd, uid, gid) };
    if status == 0 && broker_socket(fd) && fault() == Fault::OtherUser {
        // SAFETY: a successful getpeereid wrote the caller's output.
        unsafe { *uid += 1 };
    }
    status
}
/// Darwin's getsockopt, with the PeerPid, OtherProcess and ShortPid faults.
///
/// # Safety
/// getsockopt's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn getsockopt(
    fd: c_int,
    level: c_int,
    name: c_int,
    value: *mut c_void,
    length: *mut libc::socklen_t,
) -> c_int {
    let pid = broker_socket(fd) && level == libc::SOL_LOCAL && name == libc::LOCAL_PEERPID;
    if pid {
        INJECTION.with(|i| i.peer_checks.set(i.peer_checks.get() + 1));
        if fault() == Fault::PeerPid {
            set_errno(Errno(libc::ENOPROTOOPT));
            return -1;
        }
    }
    // SAFETY: libSystem's getsockopt has this signature.
    let real: unsafe extern "C" fn(
        c_int,
        c_int,
        c_int,
        *mut c_void,
        *mut libc::socklen_t,
    ) -> c_int = unsafe { std::mem::transmute(system(c"getsockopt")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    let status = unsafe { real(fd, level, name, value, length) };
    if status == 0 && pid {
        match fault() {
            // SAFETY: a successful LOCAL_PEERPID wrote one c_int.
            Fault::OtherProcess => unsafe { *value.cast::<c_int>() += 1 },
            // SAFETY: the caller's writable length.
            Fault::ShortPid => unsafe { *length = 1 },
            _ => {}
        }
    }
    status
}
/// Whether a timeout fault still has its one call to fail.
fn expiring() -> bool {
    !INJECTION.with(|i| i.expired.replace(true))
}
/// Whether a case serves a response on the broker socket `fd`.
fn serving(fd: c_int) -> bool {
    broker_socket(fd) && INJECTION.with(|i| !i.response.borrow().is_empty())
}
/// One scripted transfer on the broker socket while a case serves a
/// response, or None to pass the call on.
fn scripted(fd: c_int, length: usize, write: bool) -> Option<(isize, c_int)> {
    if !serving(fd) {
        return None;
    }
    let call = INJECTION.with(|i| {
        assert_eq!(i.peer_checks.get(), 2, "a transfer before the peer checks");
        i.transfers.set(i.transfers.get() + 1);
        i.transfers.get()
    });
    match (fault(), write) {
        (Fault::Chunked, _) if call % 7 == 1 => Some((-1, libc::EINTR)),
        (Fault::Chunked, true) => Some((length.min(5) as isize, 0)),
        (Fault::Chunked, false) => {
            let left = INJECTION.with(|i| i.response.borrow().len() - i.served.get());
            Some((length.min(7).min(left) as isize, 0))
        }
        (Fault::WriteError, true) => Some((-1, libc::ENOSPC)),
        (Fault::WriteNothing, true) => Some((0, 0)),
        (Fault::WriteOver, true) => Some((length as isize + 1, 0)),
        (Fault::ReadEnd, false) => Some((0, 0)),
        (Fault::ReadError, false) => Some((-1, libc::EIO)),
        (Fault::ReadOver, false) => Some((length as isize + 1, 0)),
        (Fault::WriteTimeout, true) | (Fault::ReadTimeout, false) if expiring() => {
            Some((-1, libc::EAGAIN))
        }
        (_, true) => Some((length as isize, 0)),
        (_, false) => {
            let left = INJECTION.with(|i| i.response.borrow().len() - i.served.get());
            Some((length.min(left) as isize, 0))
        }
    }
}
/// Darwin's send; the broker socket's sends are scripted and recorded, and
/// its first send's flags and blocking mode are noted. The broker writes
/// with send and waits in poll, never in write(2) or a blocking send.
///
/// # Safety
/// send's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn send(fd: c_int, bytes: *const c_void, length: usize, flags: c_int) -> isize {
    if broker_socket(fd) && INJECTION.with(|i| i.sending.get().is_none()) {
        // SAFETY: a scalar query of the caller's descriptor.
        let status = unsafe { libc::fcntl(fd, libc::F_GETFL) };
        let nonblocking = status >= 0 && status & libc::O_NONBLOCK != 0;
        INJECTION.with(|i| i.sending.set(Some((flags, nonblocking))));
    }
    if let Some((count, error)) = scripted(fd, length, true) {
        if count < 0 {
            set_errno(Errno(error));
        } else {
            let taken = (count as usize).min(length);
            // SAFETY: the caller's initialized bytes.
            let bytes = unsafe { std::slice::from_raw_parts(bytes.cast::<u8>(), taken) };
            INJECTION.with(|i| i.sent.borrow_mut().extend_from_slice(bytes));
        }
        return count;
    }
    // SAFETY: libSystem's send has this signature.
    let real: unsafe extern "C" fn(c_int, *const c_void, usize, c_int) -> isize =
        unsafe { std::mem::transmute(system(c"send")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(fd, bytes, length, flags) }
}
/// Darwin's recv; the broker socket's reads are served from the response.
/// The broker reads with recv and waits in poll, never in read(2).
///
/// # Safety
/// recv's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn recv(fd: c_int, bytes: *mut c_void, length: usize, flags: c_int) -> isize {
    if let Some((count, error)) = scripted(fd, length, false) {
        if count < 0 {
            set_errno(Errno(error));
        } else {
            let given = (count as usize).min(length);
            INJECTION.with(|i| {
                let response = i.response.borrow();
                let from = i.served.get();
                let given = given.min(response.len() - from);
                // SAFETY: the caller's writable bytes, `given` of them.
                unsafe {
                    std::ptr::copy_nonoverlapping(
                        response[from..].as_ptr(),
                        bytes.cast::<u8>(),
                        given,
                    )
                };
                i.served.set(from + given);
            });
        }
        return count;
    }
    // SAFETY: libSystem's recv has this signature.
    let real: unsafe extern "C" fn(c_int, *mut c_void, usize, c_int) -> isize =
        unsafe { std::mem::transmute(system(c"recv")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(fd, bytes, length, flags) }
}
/// Darwin's poll. While a case serves a response the broker socket is
/// always readable, since recv serves it, and always has room, since send
/// takes what it is offered, except under the ReadTimeout and WriteTimeout
/// faults, whose wait runs out at once. The wait's timeout is noted. Under
/// the Untimed fault the broker socket's real poll waits without one.
///
/// # Safety
/// poll's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn poll(fds: *mut libc::pollfd, count: libc::nfds_t, timeout: c_int) -> c_int {
    // SAFETY: the caller's live records, `count` of them.
    let fd = if count == 1 { unsafe { (*fds).fd } } else { -1 };
    if serving(fd) {
        INJECTION.with(|i| i.waited.set(Some(timeout)));
        // SAFETY: the caller's one live record.
        let record = unsafe { &mut *fds };
        let (ready, expiring) = if record.events & libc::POLLOUT != 0 {
            (libc::POLLOUT, Fault::WriteTimeout)
        } else {
            (libc::POLLIN, Fault::ReadTimeout)
        };
        if fault() == expiring {
            return 0;
        }
        record.revents = ready;
        return 1;
    }
    let timeout = if fault() == Fault::Untimed && broker_socket(fd) {
        -1
    } else {
        timeout
    };
    // SAFETY: libSystem's poll has this signature.
    let real: unsafe extern "C" fn(*mut libc::pollfd, libc::nfds_t, c_int) -> c_int =
        unsafe { std::mem::transmute(system(c"poll")) };
    // SAFETY: the caller's arguments, with the Untimed fault's timeout.
    unsafe { real(fds, count, timeout) }
}
/// Darwin's lstat, with the Owner fault.
///
/// # Safety
/// lstat's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn lstat(path: *const libc::c_char, out: *mut libc::stat) -> c_int {
    // SAFETY: libSystem's lstat has this signature.
    let real: unsafe extern "C" fn(*const libc::c_char, *mut libc::stat) -> c_int =
        unsafe { std::mem::transmute(system(c"lstat")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    let status = unsafe { real(path, out) };
    // SAFETY: the caller's terminated path.
    let name = unsafe { CStr::from_ptr(path) }.to_bytes();
    if status == 0 && fault() == Fault::Owner && INJECTION.with(|i| *i.owner.borrow() == name) {
        // SAFETY: a successful lstat initialized the caller's record.
        unsafe { (*out).st_uid += 1 };
        // A successful call need not clear an older error.
        set_errno(Errno(libc::ERANGE));
    }
    status
}

fn closed(fd: RawFd) {
    assert!(fd >= 0);
    // SAFETY: scalar query only; even stale descriptors are valid query inputs.
    assert_eq!(unsafe { libc::fcntl(fd, libc::F_GETFD) }, -1);
    assert_eq!(errno().0, libc::EBADF);
}
const CONNECTION: [u8; 16] = *b"connection-ident";
/// A container in a mkdtemp directory with a broker listening at
/// `c/b/ABCDEF/s`.
struct Fixture {
    path: PathBuf,
    listener: Option<UnixListener>,
    socket: Vec<u8>,
    root: Vec<u8>,
}
impl Fixture {
    fn new() -> Self {
        let mut template = b"/private/tmp/rotorfs-broker-faults.XXXXXX\0".to_vec();
        // SAFETY: a writable terminated template.
        assert!(!unsafe { libc::mkdtemp(template.as_mut_ptr().cast()) }.is_null());
        template.pop();
        let path = PathBuf::from(OsStr::from_bytes(&template));
        for directory in ["", "c", "c/b", "c/b/ABCDEF", "c/b/FORKED"] {
            let directory = path.join(directory);
            fs::create_dir_all(&directory).unwrap();
            fs::set_permissions(directory, fs::Permissions::from_mode(0o700)).unwrap();
        }
        let socket = path.join("c/b/ABCDEF/s");
        let listener = UnixListener::bind(&socket).unwrap();
        fs::set_permissions(&socket, fs::Permissions::from_mode(0o600)).unwrap();
        let root = path.join("c/b").as_os_str().as_bytes()["/private".len()..].to_vec();
        Self {
            socket: socket.as_os_str().as_bytes().to_vec(),
            path,
            listener: Some(listener),
            root,
        }
    }
    fn paths(&self, socket: &[u8]) -> Paths {
        Paths {
            socket: socket.as_ptr(),
            socket_length: socket.len(),
            root: self.root.as_ptr(),
            root_length: self.root.len(),
        }
    }
    fn valid(&self, socket: &[u8]) -> bool {
        // SAFETY: both paths live through the call.
        unsafe { RotorFSBrokerValid(&self.paths(socket)) }
    }
    /// One exchange with the broker at `socket`, its peer expected to be `pid`.
    /// connect watches for the path `socket` resolves to.
    fn exchange_with(
        &self,
        socket: &[u8],
        pid: c_int,
        operation: u32,
        argument: u32,
    ) -> (Outcome, Option<Credential>) {
        let target = fs::canonicalize(OsStr::from_bytes(socket))
            .map_or_else(|_| socket.to_vec(), |path| path.into_os_string().into_vec());
        INJECTION.with(|i| *i.target.borrow_mut() = target);
        let mut credential = MaybeUninit::<Credential>::uninit();
        // SAFETY: live paths and connection identifier, and writable storage
        // for one credential.
        let outcome = unsafe {
            RotorFSBrokerExchange(
                &self.paths(socket),
                pid,
                CONNECTION.as_ptr(),
                operation,
                argument,
                credential.as_mut_ptr(),
            )
        };
        let value = (outcome.success && operation == 0)
            // SAFETY: a successful credential exchange wrote the credential.
            .then(|| unsafe { credential.assume_init() });
        (outcome, value)
    }
    fn exchange(&self, operation: u32, argument: u32) -> (Outcome, Option<Credential>) {
        // SAFETY: getpid only reads this process's identity.
        self.exchange_with(&self.socket, unsafe { libc::getpid() }, operation, argument)
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        reset(Fault::None);
        drop(self.listener.take());
        fs::remove_dir_all(&self.path).unwrap();
    }
}
fn message(outcome: &Outcome) -> &'static str {
    // SAFETY: failures carry a static terminated message.
    unsafe { CStr::from_ptr(outcome.message) }.to_str().unwrap()
}
fn refused(outcome: &Outcome) -> (c_int, &'static str) {
    assert!(!outcome.success && outcome.descriptor == -1);
    (outcome.error, message(outcome))
}
fn text(wire: &mut [u8], at: usize, value: &[u8]) {
    wire[at..at + value.len()].copy_from_slice(value);
}
/// A valid RDMA response.
fn response() -> Vec<u8> {
    let mut wire = vec![0; size_of::<broker::TLConnectionBrokerResponseWire>()];
    put_u32(&mut wire, 0, broker::TLConnectionBrokerResponseMagic as u32);
    put_u32(
        &mut wire,
        4,
        broker::TLConnectionBrokerProtocolVersion as u32,
    );
    wire[16..18].copy_from_slice(&19820u16.to_be_bytes());
    wire[18..20].copy_from_slice(&9u16.to_be_bytes());
    wire[22..24].copy_from_slice(&8u16.to_be_bytes());
    put_u32(&mut wire, 24, 4);
    text(
        &mut wire,
        offset_of!(broker::TLConnectionBrokerResponseWire, address),
        b"127.0.0.1",
    );
    text(
        &mut wire,
        offset_of!(broker::TLConnectionBrokerResponseWire, deviceName),
        b"rdma_en3",
    );
    text(
        &mut wire,
        offset_of!(broker::TLConnectionBrokerResponseWire, shareName),
        b"Test",
    );
    text(
        &mut wire,
        offset_of!(broker::TLConnectionBrokerResponseWire, trustID),
        b"trust-identifier",
    );
    text(
        &mut wire,
        offset_of!(broker::TLConnectionBrokerResponseWire, shareID),
        b"share-identifier",
    );
    text(
        &mut wire,
        offset_of!(broker::TLConnectionBrokerResponseWire, clientGID),
        &[0x11; 16],
    );
    text(
        &mut wire,
        offset_of!(broker::TLConnectionBrokerResponseWire, serverGID),
        &[0x22; 16],
    );
    put_u32(
        &mut wire,
        offset_of!(broker::TLConnectionBrokerResponseWire, readLaneCount),
        1,
    );
    wire
}
fn serve(response: Vec<u8>) {
    INJECTION.with(|i| *i.response.borrow_mut() = response);
}

/// The send and receive buffer sizes of the socket `fd`, as getsockopt(2)
/// reads them back.
fn buffers(fd: c_int) -> (usize, usize) {
    let size = |name| {
        let mut value: c_int = 0;
        let mut length = size_of::<c_int>() as libc::socklen_t;
        // SAFETY: getsockopt(2) fills one c_int of the length given.
        let status = unsafe {
            libc::getsockopt(
                fd,
                libc::SOL_SOCKET,
                name,
                (&raw mut value).cast(),
                &mut length,
            )
        };
        assert_eq!(status, 0, "getsockopt({name}) of {fd} failed");
        value as usize
    };
    (size(libc::SO_SNDBUF), size(libc::SO_RCVBUF))
}
/// The protections, in order, then the buffer sizes.
fn protection_order() -> (Vec<c_int>, Vec<c_int>) {
    // The fcntl definition reads its argument where arm64 passes it.
    let close_on_exec = cfg!(target_arch = "aarch64").then_some(libc::F_SETFD);
    let protections: Vec<c_int> = close_on_exec
        .into_iter()
        .chain([libc::SO_NOSIGPIPE, libc::SO_RCVTIMEO, libc::SO_SNDTIMEO])
        .collect();
    let all = protections.iter().copied().chain(SIZES).collect();
    (protections, all)
}

/// The socket is protected before it connects, in this order: close-on-exec,
/// no SIGPIPE, then the receive and send timeouts; then it asks for the
/// larger send and receive buffers, and it is still blocking when it
/// connects. A protection that fails is that failure's errno, no later one is
/// tried, the socket is closed, and nothing connects.
fn protections(f: &Fixture) {
    let (order, all) = protection_order();
    for (index, &call) in order.iter().enumerate() {
        reset(if call == libc::F_SETFD {
            Fault::CloseOnExec
        } else {
            Fault::Option(call)
        });
        let (outcome, _) = f.exchange(0, 0);
        assert_eq!(
            refused(&outcome),
            (libc::ENOPROTOOPT, "broker socket failed")
        );
        let fd = captured();
        INJECTION.with(|i| {
            assert_eq!(*i.protecting.borrow(), order[..=index], "protection order");
            assert_eq!((i.protections.get(), i.peer_checks.get()), (0, 0));
        });
        reset(Fault::None);
        closed(fd);
    }
    reset(Fault::None);
    serve(response());
    let (outcome, credential) = f.exchange(0, 0);
    assert!(outcome.success && credential.is_some());
    assert_eq!(outcome.descriptor, captured());
    INJECTION.with(|i| {
        assert_eq!(*i.protecting.borrow(), all, "protection order");
        assert!(i.protections.get() == all.len() && i.cloexec.get());
        assert!(
            i.blocking.get(),
            "the socket was non-blocking when it connected"
        );
    });
    let larger = (control::SOCKET_BUFFER_BYTES, control::SOCKET_BUFFER_BYTES);
    assert_eq!(buffers(outcome.descriptor), larger);
    // SAFETY: the exchange handed this descriptor over.
    drop(unsafe { OwnedFd::from_raw_fd(outcome.descriptor) });
}

/// A buffer size the kernel refuses refuses nothing: the other size is still
/// asked for, the socket connects and is made non-blocking, the exchange
/// succeeds, and a credential's connection keeps the kernel's default for
/// each size refused and the larger buffer for the other.
fn buffer_sizes(f: &Fixture) {
    let (_, all) = protection_order();
    let (pair, _peer) = UnixStream::pair().unwrap();
    let defaults = buffers(pair.as_raw_fd());
    let larger = control::SOCKET_BUFFER_BYTES;
    assert!(defaults.0 < larger && defaults.1 < larger);
    for (fault, expected) in [
        (Fault::Option(libc::SO_SNDBUF), (defaults.0, larger)),
        (Fault::Option(libc::SO_RCVBUF), (larger, defaults.1)),
        (Fault::Sizes, defaults),
    ] {
        for operation in [0, 1] {
            reset(fault);
            serve(response());
            let (outcome, credential) = f.exchange(operation, 0);
            assert!(outcome.success && outcome.error == 0);
            INJECTION.with(|i| {
                assert_eq!(*i.protecting.borrow(), all, "protection order");
                assert_eq!((i.protections.get(), i.peer_checks.get()), (all.len(), 2));
                assert_eq!(i.sending.get(), Some((libc::MSG_NOSIGNAL, true)));
            });
            if operation == 0 {
                assert!(credential.is_some());
                assert_eq!(outcome.descriptor, captured());
                assert_eq!(buffers(outcome.descriptor), expected);
                // SAFETY: the exchange handed this descriptor over.
                drop(unsafe { OwnedFd::from_raw_fd(outcome.descriptor) });
            } else {
                assert_eq!(outcome.descriptor, -1);
                let fd = captured();
                reset(Fault::None);
                closed(fd);
            }
        }
    }
}

/// A connect that fails is that failure's errno, no peer is checked, and the
/// socket is closed.
fn refused_connect(f: &Fixture) {
    reset(Fault::Connect);
    let (outcome, _) = f.exchange(0, 0);
    assert_eq!(
        refused(&outcome),
        (
            libc::ECONNREFUSED,
            "foreground credential broker is unavailable"
        )
    );
    let fd = captured();
    INJECTION.with(|i| assert_eq!(i.peer_checks.get(), 0));
    reset(Fault::None);
    closed(fd);
}

/// The socket connects to the path its spelling resolves to, the path the
/// checks read, not to the spelling given: through /tmp rather than
/// /private/tmp, through a `..`, and through a link to the container.
fn resolved_target(f: &Fixture) {
    let alias = f.path.join("alias");
    symlink(f.path.join("c"), &alias).unwrap();
    for given in [
        f.socket["/private".len()..].to_vec(),
        [f.path.as_os_str().as_bytes(), b"/c/b/../b/ABCDEF/s"].concat(),
        [alias.as_os_str().as_bytes(), b"/b/ABCDEF/s"].concat(),
    ] {
        assert_ne!(given, f.socket);
        reset(Fault::None);
        // A terminal-session report connects and writes, and reads nothing.
        // Its one send carries MSG_NOSIGNAL on the socket made non-blocking.
        // SAFETY: getpid only reads this process's identity.
        let (outcome, _) = f.exchange_with(&given, unsafe { libc::getpid() }, 1, 0);
        assert!(outcome.success && captured() >= 0);
        INJECTION.with(|i| {
            assert_eq!(*i.connected.borrow(), f.socket);
            assert_eq!(i.sending.get(), Some((libc::MSG_NOSIGNAL, true)));
        });
    }
    fs::remove_file(alias).unwrap();
}

/// A peer that is not this user, or not the process the request names, or
/// whose identity cannot be read, is refused before any byte is sent, and
/// the socket is closed. The broker socket's transfers are scripted and
/// counted, so a request sent to such a peer would show.
fn peer_identity(f: &Fixture) {
    for fault in [
        Fault::PeerUid,
        Fault::OtherUser,
        Fault::PeerPid,
        Fault::OtherProcess,
        Fault::ShortPid,
    ] {
        reset(fault);
        serve(response());
        let (outcome, _) = f.exchange(0, 0);
        assert_eq!(
            refused(&outcome),
            (
                libc::EPERM,
                "foreground credential broker identity mismatch"
            )
        );
        let fd = captured();
        INJECTION.with(|i| assert_eq!((i.transfers.get(), i.sent.borrow().len()), (0, 0)));
        reset(Fault::None);
        closed(fd);
    }
}

/// Transfers retry interrupted calls and continue short ones, so the broker
/// reads the whole request and the decoder the whole response. Every send
/// carries MSG_NOSIGNAL on the socket made non-blocking. A send error is its
/// errno; a send that finds no room, like a read that finds nothing, waits
/// in poll for the socket timeout, whose expiry is EAGAIN, not retried; a
/// send that moves nothing, or any call that claims more than it was
/// offered, is EIO; a read that meets end of file is ECONNRESET. Each failure
/// names its request and closes the socket.
fn transfers(f: &Fixture) {
    reset(Fault::Chunked);
    serve(response());
    let (outcome, credential) = f.exchange(0, 2);
    assert!(outcome.success && outcome.error == 0);
    let credential = credential.unwrap();
    assert_eq!(
        &credential.address[..credential.address_length as usize],
        b"127.0.0.1"
    );
    INJECTION.with(|i| {
        let sent = i.sent.borrow();
        assert_eq!(sent.len(), 24);
        assert_eq!(
            sent[..4],
            (broker::TLConnectionBrokerReadWriteIntentMagic as u32).to_be_bytes()
        );
        assert_eq!(sent[8..24], CONNECTION);
        assert_eq!(
            i.served.get(),
            size_of::<broker::TLConnectionBrokerResponseWire>()
        );
        assert!(i.transfers.get() > (24 / 5 + 1020 / 7) as u32);
        assert_eq!(i.sending.get(), Some((libc::MSG_NOSIGNAL, true)));
        // A chunk shorter than the call offered or asked for fills or
        // empties the socket as far as the call knows, so the next send or
        // recv waits in poll first.
        assert_eq!(i.waited.get(), Some(10_000));
    });
    // SAFETY: the exchange handed this descriptor over.
    drop(unsafe { OwnedFd::from_raw_fd(outcome.descriptor) });
    for (operation, argument, length) in [(1, 0, 24), (3, 2, 28)] {
        reset(Fault::Chunked);
        serve(response());
        let (outcome, _) = f.exchange(operation, argument);
        assert!(outcome.success && outcome.descriptor == -1);
        let fd = captured();
        INJECTION.with(|i| assert_eq!(i.sent.borrow().len(), length));
        reset(Fault::None);
        closed(fd);
    }
    for (fault, operation, expected) in [
        (
            Fault::WriteError,
            0,
            (libc::ENOSPC, "credential exchange failed"),
        ),
        (
            Fault::WriteError,
            1,
            (libc::ENOSPC, "terminal session report failed"),
        ),
        (Fault::WriteError, 3, (libc::ENOSPC, "resume report failed")),
        (
            Fault::WriteTimeout,
            0,
            (libc::EAGAIN, "credential exchange failed"),
        ),
        (
            Fault::WriteTimeout,
            1,
            (libc::EAGAIN, "terminal session report failed"),
        ),
        (
            Fault::WriteTimeout,
            3,
            (libc::EAGAIN, "resume report failed"),
        ),
        (
            Fault::ReadTimeout,
            0,
            (libc::EAGAIN, "credential exchange failed"),
        ),
        (
            Fault::WriteNothing,
            0,
            (libc::EIO, "credential exchange failed"),
        ),
        (
            Fault::WriteOver,
            0,
            (libc::EIO, "credential exchange failed"),
        ),
        (
            Fault::ReadEnd,
            0,
            (libc::ECONNRESET, "credential exchange failed"),
        ),
        (
            Fault::ReadError,
            0,
            (libc::EIO, "credential exchange failed"),
        ),
        (
            Fault::ReadOver,
            0,
            (libc::EIO, "credential exchange failed"),
        ),
    ] {
        reset(fault);
        serve(response());
        let (outcome, _) = f.exchange(operation, 0);
        assert_eq!(refused(&outcome), expected);
        // A read that finds nothing and a send that finds no room wait in
        // poll for the socket timeout, which SO_RCVTIMEO and SO_SNDTIMEO do
        // not bound there; nothing else waits.
        let timeout = matches!(fault, Fault::ReadTimeout | Fault::WriteTimeout).then_some(10_000);
        assert_eq!(INJECTION.with(|i| i.waited.get()), timeout);
        let fd = captured();
        reset(Fault::None);
        closed(fd);
    }
    let mut wrong = response();
    put_u32(&mut wrong, 0, 0);
    reset(Fault::Chunked);
    serve(wrong);
    let (outcome, _) = f.exchange(0, 0);
    assert_eq!(
        refused(&outcome),
        (libc::EPROTO, "invalid credential response")
    );
    let fd = captured();
    reset(Fault::None);
    closed(fd);
}

/// A connected socket that cannot be made non-blocking is refused with that
/// failure's errno after the peer checks, before any byte is sent, and the
/// socket is closed.
fn nonblocking(f: &Fixture) {
    // The fcntl definition reads its argument where arm64 passes it.
    if !cfg!(target_arch = "aarch64") {
        return;
    }
    reset(Fault::Nonblock);
    serve(response());
    let (outcome, _) = f.exchange(0, 0);
    assert_eq!(refused(&outcome), (libc::EINVAL, "broker socket failed"));
    let fd = captured();
    INJECTION.with(|i| {
        assert_eq!((i.peer_checks.get(), i.transfers.get()), (2, 0));
        assert_eq!((i.sending.get(), i.sent.borrow().len()), (None, 0));
    });
    reset(Fault::None);
    closed(fd);
}

/// With no descriptor left under the process limit, the socket cannot be
/// created: EMFILE.
fn descriptor_limit(f: &Fixture) {
    // SAFETY: dup and close of a standard descriptor find the lowest free one.
    let lowest = unsafe { libc::dup(0) };
    assert!(lowest >= 0);
    // SAFETY: the duplicate just made.
    unsafe { libc::close(lowest) };
    let mut limit = libc::rlimit {
        rlim_cur: 0,
        rlim_max: 0,
    };
    // SAFETY: a writable limit record.
    let status = unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, &mut limit) };
    assert_eq!(status, 0);
    let tight = libc::rlimit {
        rlim_cur: lowest as libc::rlim_t,
        ..limit
    };
    // SAFETY: a readable limit record; the soft limit only falls.
    assert_eq!(unsafe { libc::setrlimit(libc::RLIMIT_NOFILE, &tight) }, 0);
    reset(Fault::None);
    let (outcome, _) = f.exchange(0, 0);
    // SAFETY: the limit read above, restored.
    assert_eq!(unsafe { libc::setrlimit(libc::RLIMIT_NOFILE, &limit) }, 0);
    assert_eq!(refused(&outcome), (libc::EMFILE, "broker socket failed"));
    assert_eq!(captured(), -1);
}

/// A broker in a forked child: the peer is that process, so a request that
/// names it succeeds and one that names this process is refused. The
/// exchanges wait for the child without the socket timeout, so a slow child
/// is waited for, and one that ends early ends the wait.
fn forked_peer(f: &Fixture) {
    reset(Fault::Untimed);
    let socket = f.path.join("c/b/FORKED/s");
    let mut ready = [0; 2];
    // SAFETY: a writable pair of descriptors.
    assert_eq!(unsafe { libc::pipe(ready.as_mut_ptr()) }, 0);
    // SAFETY: this process is single-threaded here; the child serves two
    // connections and exits.
    let child = unsafe { libc::fork() };
    assert!(child >= 0);
    if child == 0 {
        // SAFETY: a plain timer for this child; its default action ends a
        // child that is stuck, and with it the parent's wait for its answer.
        // The parent's two exchanges end it long before.
        unsafe { libc::alarm(120) };
        let listener = UnixListener::bind(&socket).unwrap();
        fs::set_permissions(&socket, fs::Permissions::from_mode(0o600)).unwrap();
        // SAFETY: the pipe's write end, one initialized byte.
        let written = unsafe { libc::write(ready[1], [1u8].as_ptr().cast(), 1) };
        assert_eq!(written, 1);
        let (mut stream, _) = listener.accept().unwrap();
        let mut request = [0; 24];
        stream.read_exact(&mut request).unwrap();
        stream.write_all(&response()).unwrap();
        let mut rest = Vec::new();
        stream.read_to_end(&mut rest).unwrap();
        let (mut stream, _) = listener.accept().unwrap();
        stream.read_to_end(&mut rest).unwrap();
        // SAFETY: leave the child without running the parent's destructors.
        unsafe { libc::_exit(if rest.is_empty() { 0 } else { 1 }) };
    }
    // The parent keeps only the read end, so a child that ends before it
    // listens ends the read rather than leave it waiting.
    // SAFETY: the pipe's write end, which only the child writes.
    unsafe { libc::close(ready[1]) };
    let mut byte = [0u8];
    // SAFETY: the pipe's read end and one writable byte.
    let count = unsafe { libc::read(ready[0], byte.as_mut_ptr().cast(), 1) };
    assert_eq!(count, 1, "the forked broker ended before it listened");
    let path = socket.as_os_str().as_bytes();
    let (outcome, credential) = f.exchange_with(path, child, 0, 0);
    assert!(outcome.success && credential.is_some());
    // SAFETY: the exchange handed this descriptor over.
    drop(unsafe { OwnedFd::from_raw_fd(outcome.descriptor) });
    // SAFETY: getpid only reads this process's identity.
    let (outcome, _) = f.exchange_with(path, unsafe { libc::getpid() }, 0, 0);
    assert_eq!(
        refused(&outcome),
        (
            libc::EPERM,
            "foreground credential broker identity mismatch"
        )
    );
    let mut status = 0;
    // SAFETY: our own child and a writable status.
    assert_eq!(unsafe { libc::waitpid(child, &mut status, 0) }, child);
    assert!(libc::WIFEXITED(status) && libc::WEXITSTATUS(status) == 0);
    // SAFETY: the pipe's read end, which this case opened.
    unsafe { libc::close(ready[0]) };
    fs::remove_file(socket).unwrap();
}

/// The broker root, the session directory and the socket must each be this
/// user's; another owner on any one refuses the path.
fn owners(f: &Fixture) {
    reset(Fault::None);
    assert!(f.valid(&f.socket));
    let real = |relative: &str| f.path.join(relative).as_os_str().as_bytes().to_vec();
    for owner in [
        f.root.clone(),
        [f.root.as_slice(), b"/ABCDEF"].concat(),
        real("c/b/ABCDEF/s"),
    ] {
        reset(Fault::Owner);
        INJECTION.with(|i| *i.owner.borrow_mut() = owner.clone());
        assert!(!f.valid(&f.socket));
    }
    reset(Fault::None);
    assert!(f.valid(&f.socket));
}

/// A path starting with a tilde counts as absolute and is read against the
/// working directory, so it names the container's socket only from a
/// directory where `~` leads there.
fn working_directory(f: &Fixture) {
    reset(Fault::None);
    let start = std::env::current_dir().unwrap();
    fs::create_dir(f.path.join("tl")).unwrap();
    symlink(f.path.join("c"), f.path.join("tl/~")).unwrap();
    std::env::set_current_dir(f.path.join("tl")).unwrap();
    assert!(f.valid(b"~/b/ABCDEF/s"));
    assert!(!f.valid(b"~"));
    assert!(!f.valid(b"b/ABCDEF/s"));
    std::env::set_current_dir(&f.path).unwrap();
    assert!(!f.valid(b"~/b/ABCDEF/s"));
    std::env::set_current_dir(f.path.join("c")).unwrap();
    assert!(!f.valid(b"b/ABCDEF/s"));
    std::env::set_current_dir(start).unwrap();
}

type Case = fn(&Fixture);
fn main() {
    let cases: [(&str, Case); 11] = [
        ("protections", protections),
        ("buffer_sizes", buffer_sizes),
        ("refused_connect", refused_connect),
        ("resolved_target", resolved_target),
        ("peer_identity", peer_identity),
        ("nonblocking", nonblocking),
        ("transfers", transfers),
        ("descriptor_limit", descriptor_limit),
        ("forked_peer", forked_peer),
        ("owners", owners),
        ("working_directory", working_directory),
    ];
    let fixture = Fixture::new();
    for (name, case) in cases {
        case(&fixture);
        println!("broker fault {name} ... ok");
    }
    println!("broker faults: {} cases passed", cases.len());
}
