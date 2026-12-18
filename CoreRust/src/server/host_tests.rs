//! The host's contract: the configuration and channel table at their header
//! offsets, the event lines byte for byte, the read profile's lines, the
//! channel adapters over a socketpair channel table, thread launch, and the
//! control loop over the control descriptor. The owner's tests run whole
//! servers over the same channel table (owner_tests.rs).
use super::*;
use std::{
    io::Read as _,
    mem::offset_of,
    os::unix::{
        ffi::OsStrExt,
        fs::{FileExt, MetadataExt},
        net::UnixStream,
    },
    sync::Condvar,
};

/// A gate a channel's hello read waits at once, while the test acts.
#[derive(Default)]
pub(in crate::server) struct Gate {
    /// (armed, arrived, released)
    state: Mutex<(bool, bool, bool)>,
    changed: Condvar,
}
impl Gate {
    pub(in crate::server) fn armed() -> Arc<Self> {
        let gate = Arc::new(Self::default());
        lock(&gate.state).0 = true;
        gate
    }
    fn pass(&self) {
        let mut state = lock(&self.state);
        if !state.0 {
            return;
        }
        state.1 = true;
        self.changed.notify_all();
        while !state.2 {
            state = self.changed.wait(state).unwrap();
        }
        state.0 = false;
    }
    pub(in crate::server) fn wait_for_arrival(&self) {
        let mut state = lock(&self.state);
        while !state.1 {
            state = self.changed.wait(state).unwrap();
        }
    }
    pub(in crate::server) fn release(&self) {
        lock(&self.state).2 = true;
        self.changed.notify_all();
    }
}

/// A channel over one end of a socketpair, as the socketpair channel table
/// reaches it. A retain is its own duplicate of the descriptor, so a
/// cancellation still reaches the socket after the owner's descriptor
/// number is reused.
pub(in crate::server) struct Socket {
    fd: OwnedFd,
    link: Option<&'static CStr>,
    arrival: Option<&'static CStr>,
    fingerprint: [u8; 64],
    pub(in crate::server) finishes: Arc<AtomicU64>,
    gate: Option<Arc<Gate>>,
}
impl Socket {
    pub(in crate::server) fn new(fd: OwnedFd, fingerprint: [u8; 64]) -> Self {
        Self {
            fd,
            link: None,
            arrival: None,
            fingerprint,
            finishes: Arc::default(),
            gate: None,
        }
    }
    pub(in crate::server) fn gated(mut self, gate: Arc<Gate>) -> Self {
        self.gate = Some(gate);
        self
    }
    pub(in crate::server) fn linked(mut self, link: &'static CStr) -> Self {
        self.link = Some(link);
        self
    }
    /// A channel the host saw arrive over the interface `name`.
    pub(in crate::server) fn arriving(mut self, name: &'static CStr) -> Self {
        self.arrival = Some(name);
        self
    }
    /// The channel pointer the server takes.
    pub(in crate::server) fn into_channel(self) -> *mut c_void {
        Box::into_raw(Box::new(self)).cast()
    }
}
/// # Safety
/// A live socket channel.
unsafe fn socket<'a>(channel: *mut c_void) -> &'a Socket {
    // SAFETY: the caller's live channel.
    unsafe { &*channel.cast::<Socket>() }
}
fn poll(fd: c_int, events: i16, timeout: c_int) -> (c_int, i16) {
    let mut event = libc::pollfd {
        fd,
        events,
        revents: 0,
    };
    // SAFETY: one exclusive poll record.
    let ready = unsafe { libc::poll(&mut event, 1, timeout) };
    (ready, event.revents)
}
unsafe extern "C" fn socket_read(
    channel: *mut c_void,
    bytes: *mut u8,
    length: usize,
    timeout: c_int,
) -> isize {
    // SAFETY: the server's live channel.
    let socket = unsafe { socket(channel) };
    if let Some(gate) = &socket.gate
        && length == size_of::<protocol::TLShareHelloWire>()
    {
        gate.pass();
    }
    let fd = socket.fd.as_raw_fd();
    match poll(fd, libc::POLLIN, timeout) {
        (0, _) => return 0,
        (ready, _) if ready < 0 => {
            return if errno().0 == libc::EINTR {
                0
            } else {
                -(errno().0 as isize)
            };
        }
        _ => {}
    }
    // SAFETY: the server's writable range.
    let count = unsafe { libc::recv(fd, bytes.cast(), length, libc::MSG_DONTWAIT) };
    match count {
        count if count > 0 => count,
        0 => -(libc::ECONNRESET as isize),
        _ if matches!(errno().0, libc::EAGAIN | libc::EINTR) => 0,
        _ => -(errno().0 as isize),
    }
}
/// Refuses an empty write, as the TLS channel does: an empty write must not
/// hide a closed session.
unsafe extern "C" fn socket_write(
    channel: *mut c_void,
    bytes: *const u8,
    length: usize,
    timeout: c_int,
) -> c_int {
    if length == 0 {
        return libc::EINVAL;
    }
    // SAFETY: the server's live channel.
    let fd = unsafe { socket(channel) }.fd.as_raw_fd();
    let deadline = seconds() + timeout as f64 / 1000.;
    let mut done = 0;
    while done < length {
        let remaining = deadline - seconds();
        if remaining <= 0. {
            return libc::ETIMEDOUT;
        }
        let (ready, _) = poll(fd, libc::POLLOUT, milliseconds(remaining, c_int::MAX));
        if ready <= 0 {
            continue;
        }
        // SAFETY: the server's initialized range.
        let count = unsafe {
            libc::send(
                fd,
                bytes.wrapping_add(done).cast(),
                length - done,
                libc::MSG_DONTWAIT,
            )
        };
        if count < 0 && matches!(errno().0, libc::EAGAIN | libc::EINTR) {
            continue;
        }
        if count <= 0 {
            return nonzero(errno().0);
        }
        done += count as usize;
    }
    0
}
unsafe extern "C" fn socket_finish(channel: *mut c_void, _: c_int) -> c_int {
    // SAFETY: the server's live channel.
    let socket = unsafe { socket(channel) };
    socket.finishes.fetch_add(1, SeqCst);
    // SAFETY: the channel's own descriptor.
    if unsafe { libc::shutdown(socket.fd.as_raw_fd(), libc::SHUT_WR) } == 0 {
        0
    } else {
        errno().0
    }
}
unsafe extern "C" fn socket_wait_readable(channel: *mut c_void, timeout: c_int) -> c_int {
    // SAFETY: the server's live channel.
    let fd = unsafe { socket(channel) }.fd.as_raw_fd();
    match poll(fd, libc::POLLIN, timeout) {
        (0, _) => 0,
        (ready, _) if ready < 0 => {
            if errno().0 == libc::EINTR {
                0
            } else {
                -errno().0
            }
        }
        (_, revents) if revents & libc::POLLIN != 0 => 1,
        _ => -libc::ECONNRESET,
    }
}
unsafe extern "C" fn socket_peer_closed(channel: *mut c_void) -> c_int {
    // SAFETY: the server's live channel.
    let fd = unsafe { socket(channel) }.fd.as_raw_fd();
    match poll(fd, libc::POLLIN, 0) {
        (ready, _) if ready < 0 => {
            if errno().0 == libc::EINTR {
                0
            } else {
                errno().0
            }
        }
        (ready, revents)
            if ready > 0 && revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL) != 0 =>
        {
            libc::ECONNRESET
        }
        _ => 0,
    }
}
unsafe extern "C" fn socket_cancel(channel: *mut c_void) {
    // SAFETY: the server's live channel and its own descriptor.
    unsafe { libc::shutdown(socket(channel).fd.as_raw_fd(), libc::SHUT_RDWR) };
}
unsafe extern "C" fn socket_retain(channel: *mut c_void) -> *mut c_void {
    // SAFETY: the server's live channel.
    let socket = unsafe { socket(channel) };
    let Ok(fd) = socket.fd.try_clone() else {
        return ptr::null_mut();
    };
    Socket {
        fd,
        link: socket.link,
        arrival: socket.arrival,
        fingerprint: socket.fingerprint,
        finishes: Arc::clone(&socket.finishes),
        gate: None,
    }
    .into_channel()
}
unsafe extern "C" fn socket_release(channel: *mut c_void) {
    // SAFETY: one retain of a socket channel, dropped once.
    drop(unsafe { Box::from_raw(channel.cast::<Socket>()) });
}
unsafe extern "C" fn socket_link_class(channel: *mut c_void) -> *const c_char {
    // SAFETY: the server's live channel.
    unsafe { socket(channel) }
        .link
        .map_or(ptr::null(), CStr::as_ptr)
}
unsafe extern "C" fn socket_peer_fingerprint(channel: *mut c_void, out: *mut c_char) -> c_int {
    // SAFETY: the server's live channel and its 65-byte output.
    unsafe {
        ptr::copy_nonoverlapping(socket(channel).fingerprint.as_ptr(), out.cast(), 64);
        *out.add(64) = 0;
    }
    0
}
unsafe extern "C" fn socket_peer_certificate(_: *mut c_void, _: *mut u8, _: *mut usize) -> c_int {
    libc::ENOTSUP
}
/// The interface the channel arrived over and its NUL, copied whole as the
/// host's 16-byte output takes it, or ENOENT when it names none.
unsafe extern "C" fn socket_arrival_interface(channel: *mut c_void, out: *mut c_char) -> c_int {
    // SAFETY: the server's live channel.
    let Some(name) = unsafe { socket(channel) }.arrival else {
        return libc::ENOENT;
    };
    let bytes = name.to_bytes_with_nul();
    assert!(bytes.len() <= libc::IF_NAMESIZE);
    // SAFETY: the server's 16-byte output.
    unsafe { ptr::copy_nonoverlapping(bytes.as_ptr(), out.cast(), bytes.len()) };
    0
}
pub(in crate::server) static SOCKETS: ChannelTable = ChannelTable {
    read: Some(socket_read),
    write: Some(socket_write),
    finish: Some(socket_finish),
    wait_readable: Some(socket_wait_readable),
    peer_closed: Some(socket_peer_closed),
    cancel: Some(socket_cancel),
    retain: Some(socket_retain),
    release: Some(socket_release),
    link_class: Some(socket_link_class),
    peer_fingerprint: Some(socket_peer_fingerprint),
    peer_certificate: Some(socket_peer_certificate),
    arrival_interface: Some(socket_arrival_interface),
};
/// A connected socketpair whose ends raise no SIGPIPE and close on exec, so
/// a child test process holds neither end open.
pub(in crate::server) fn socket_pair() -> (OwnedFd, OwnedFd) {
    let mut pair = [0; 2];
    // SAFETY: an exclusive two-descriptor output.
    let made = unsafe { libc::socketpair(libc::AF_UNIX, libc::SOCK_STREAM, 0, pair.as_mut_ptr()) };
    assert_eq!(made, 0);
    for fd in pair {
        let yes: c_int = 1;
        // SAFETY: a socket of the pair and an initialized option.
        unsafe {
            libc::setsockopt(
                fd,
                libc::SOL_SOCKET,
                libc::SO_NOSIGPIPE,
                ptr::from_ref(&yes).cast(),
                size_of::<c_int>() as libc::socklen_t,
            )
        };
        // SAFETY: a socket of the pair, whose descriptor flags are ours.
        let flagged = unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) };
        assert_eq!(flagged, 0);
    }
    // SAFETY: the pair's descriptors are this call's alone.
    unsafe { (OwnedFd::from_raw_fd(pair[0]), OwnedFd::from_raw_fd(pair[1])) }
}
/// An unlinked file the server's event lines land in.
pub(in crate::server) struct EventFile(std::fs::File);
impl EventFile {
    pub(in crate::server) fn new() -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let path = format!(
            "/private/tmp/rotorfs-events-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Relaxed)
        );
        // A run that was killed leaves its file, and a later process may
        // have its ID: such a file goes before this one is made.
        let _ = std::fs::remove_file(&path);
        let file = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .open(&path)
            .unwrap();
        std::fs::remove_file(path).unwrap();
        Self(file)
    }
    pub(in crate::server) fn fd(&self) -> c_int {
        self.0.as_raw_fd()
    }
    pub(in crate::server) fn text(&self) -> String {
        let length = self.0.metadata().unwrap().len() as usize;
        let mut bytes = vec![0; length];
        self.0.read_exact_at(&mut bytes, 0).unwrap();
        String::from_utf8(bytes).unwrap()
    }
}
/// The lines hosts' log callbacks took, each with its level, under the tag
/// its host's context carries.
static LOGGED: Mutex<Vec<(usize, c_int, String)>> = Mutex::new(Vec::new());
unsafe extern "C" fn record_log(context: *mut c_void, level: c_int, line: *const c_char) {
    // SAFETY: the server's terminated line.
    let line = unsafe { CStr::from_ptr(line) }.to_str().unwrap().to_owned();
    lock(&LOGGED).push((context.addr(), level, line));
}
fn logged(tag: usize) -> Vec<(c_int, String)> {
    lock(&LOGGED)
        .iter()
        .filter(|(context, _, _)| *context == tag)
        .map(|(_, level, line)| (*level, line.clone()))
        .collect()
}
/// A host over the socketpair channel table, logging under `tag`.
fn test_host(tag: usize, events: OwnedFd, faults: Faults) -> Host {
    let (control, _) = socket_pair();
    Host {
        channel: ChannelIo::complete(&SOCKETS).unwrap(),
        context: ptr::without_provenance_mut(tag),
        log: Some(record_log),
        fast_reads: None,
        faults,
        events: Events::new(events),
        control,
        control_stop: AtomicBool::new(false),
        control_thread: Mutex::new(None),
    }
}
pub(in crate::server) const FINGERPRINT: &[u8; 64] =
    b"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
pub(in crate::server) const NO_FAULTS: Faults = Faults {
    injected_status: None,
};

#[test]
fn configuration_and_channel_table_keep_their_header_offsets() {
    for (field, offset) in [
        (offset_of!(HostConfig, root), 0),
        (offset_of!(HostConfig, share), 4),
        (offset_of!(HostConfig, name), 24),
        (offset_of!(HostConfig, read_only), 32),
        (offset_of!(HostConfig, address), 40),
        (offset_of!(HostConfig, port), 48),
        (offset_of!(HostConfig, peers), 56),
        (offset_of!(HostConfig, peer_count), 64),
        (offset_of!(HostConfig, telemetry), 72),
        (offset_of!(HostConfig, events), 80),
        (offset_of!(HostConfig, control), 84),
        (offset_of!(HostConfig, channel), 88),
        (offset_of!(HostConfig, context), 96),
        (offset_of!(HostConfig, log), 104),
        (offset_of!(HostConfig, fast_reads), 112),
        (offset_of!(HostConfig, faults), 120),
        (offset_of!(Change, path), 0),
        (offset_of!(Change, flags), 8),
        (offset_of!(ChannelTable, read), 0),
        (offset_of!(ChannelTable, write), 8),
        (offset_of!(ChannelTable, finish), 16),
        (offset_of!(ChannelTable, wait_readable), 24),
        (offset_of!(ChannelTable, peer_closed), 32),
        (offset_of!(ChannelTable, cancel), 40),
        (offset_of!(ChannelTable, retain), 48),
        (offset_of!(ChannelTable, release), 56),
        (offset_of!(ChannelTable, link_class), 64),
        (offset_of!(ChannelTable, peer_fingerprint), 72),
        (offset_of!(ChannelTable, peer_certificate), 80),
        (offset_of!(ChannelTable, arrival_interface), 88),
    ] {
        assert_eq!(field as u64, offset);
    }
}

#[test]
fn identifiers_are_lowercase_uuid_text() {
    let bytes = [
        0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd,
        0xef,
    ];
    assert_eq!(&uuid(&bytes), b"01234567-89ab-cdef-0123-456789abcdef");
    assert_eq!(&uuid(&[0; 16]), b"00000000-0000-0000-0000-000000000000");
}

/// The lines the supervisor decodes, byte for byte.
#[test]
fn event_lines_keep_their_contract_byte_for_byte() {
    let share = [0x11; 16];
    let trust = [0x22; 16];
    assert_eq!(
        String::from_utf8(ready_line(&share)).unwrap(),
        "{\"event\":\"share_ready\",\"shareID\":\"11111111-1111-1111-1111-111111111111\"}\n"
    );
    let base = "\"shareID\":\"11111111-1111-1111-1111-111111111111\",\
         \"trustID\":\"22222222-2222-2222-2222-222222222222\",\
         \"clientFingerprint\":\"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\"";
    for (link, text) in [
        (Some("ethernet"), "\"ethernet\""),
        (Some("wifi"), "\"wifi\""),
        (Some("thunderbolt"), "\"thunderbolt\""),
        (None, "null"),
    ] {
        let line = session_line(
            "session_connected",
            &share,
            &trust,
            FINGERPRINT,
            false,
            "authenticated_tcp",
            link,
            None,
        );
        assert_eq!(
            String::from_utf8(line).unwrap(),
            format!(
                "{{\"event\":\"session_connected\",{base},\"access\":\"read_only\",\
                 \"runtimeTransport\":\"authenticated_tcp\",\"linkClass\":{text}}}\n"
            )
        );
    }
    let line = session_line(
        "session_disconnected",
        &share,
        &trust,
        FINGERPRINT,
        true,
        "rdma",
        None,
        Some(Telemetry {
            observed: 10_000_000_000,
            session: [
                0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0x01, 0x23, 0x45, 0x67, 0x89, 0xab,
                0xcd, 0xef,
            ],
            read: 1000,
            written: 2000,
        }),
    );
    assert_eq!(
        String::from_utf8(line).unwrap(),
        format!(
            "{{\"event\":\"session_disconnected\",{base},\"access\":\"read_write\",\
             \"runtimeTransport\":\"rdma\",\"linkClass\":null,\
             \"telemetryObservedAtNanoseconds\":10000000000,\
             \"telemetrySessionID\":\"01234567-89ab-cdef-0123-456789abcdef\",\
             \"telemetryReadBytes\":1000,\"telemetryWrittenBytes\":2000}}\n"
        )
    );
    // A fingerprint record ends at its first NUL.
    let mut short = *FINGERPRINT;
    short[8] = 0;
    let line = String::from_utf8(session_line(
        "session_connected",
        &share,
        &trust,
        &short,
        true,
        "rdma",
        None,
        None,
    ))
    .unwrap();
    assert!(line.contains("\"clientFingerprint\":\"01234567\","));
}

pub(in crate::server) fn control_wire(command: u64, fingerprint: &[u8; 64]) -> [u8; 188] {
    let mut wire = [0; 188];
    wire[0..4].copy_from_slice(&(protocol::TLShareServerControlMagic as u32).to_be_bytes());
    wire[4..8].copy_from_slice(&(protocol::TLShareServerControlVersion as u32).to_be_bytes());
    wire[8..12].copy_from_slice(&(command as u32).to_be_bytes());
    wire[27] = 7;
    wire[28..44].fill(0x11);
    wire[44..60].fill(0x22);
    wire[60..124].copy_from_slice(fingerprint);
    wire
}

#[test]
fn control_results_keep_their_contract_byte_for_byte() {
    let ids = "\"shareID\":\"11111111-1111-1111-1111-111111111111\",\
               \"trustID\":\"22222222-2222-2222-2222-222222222222\"";
    let line = control_line(&control_wire(2, FINGERPRINT), None, true, Some("rdma"));
    assert_eq!(
        String::from_utf8(line).unwrap(),
        format!(
            "{{\"event\":\"control_result\",\"requestID\":\"00000000-0000-0000-0000-000000000007\",\
             \"command\":2,\"success\":true,{ids},\
             \"clientFingerprint\":\"{}\",\"access\":\"read_write\",\
             \"runtimeTransport\":\"rdma\"}}\n",
            std::str::from_utf8(FINGERPRINT).unwrap()
        )
    );
    // A failure names its code and the supervisor's message; a fingerprint
    // that is not 64 hexadecimal digits is left out; no session has no
    // transport.
    let mut bad = *FINGERPRINT;
    bad[63] = b'z';
    for (code, message) in [
        ("invalid_request", "The control request is invalid."),
        ("wrong_share", "The request identifies a different share."),
        (
            "not_connected",
            "No matching authenticated session is active.",
        ),
        (
            "not_authorized",
            "The trust identity is not authorized for this share.",
        ),
        ("registry_full", "The trusted-peer registry is full."),
        ("peer_busy", "The trusted peer is still being removed."),
        (
            "timeout",
            "The target session did not stop before the deadline.",
        ),
        ("wait_failed", "Waiting for the target session failed."),
        ("join_failed", "Joining the target session worker failed."),
        (
            "cancel_failed",
            "The target session cancellation handle could not be owned.",
        ),
        (
            "session_not_reset",
            "The target session could not be invalidated.",
        ),
    ] {
        let code_text = CString::new(code).unwrap();
        let line = control_line(&control_wire(3, &bad), Some(&code_text), false, None);
        assert_eq!(
            String::from_utf8(line).unwrap(),
            format!(
                "{{\"event\":\"control_result\",\"requestID\":\"00000000-0000-0000-0000-000000000007\",\
                 \"command\":3,\"success\":false,\"code\":\"{code}\",\"message\":\"{message}\",{ids},\
                 \"clientFingerprint\":\"\",\"access\":\"read_only\",\"runtimeTransport\":null}}\n"
            )
        );
    }
}

/// Every host's events name each session's own transport.
#[test]
fn runtime_transport_is_the_sessions_own() {
    assert_eq!(transport_name(true), "authenticated_tcp");
    assert_eq!(transport_name(false), "rdma");
}

static PAGE_CLOCK: Mutex<f64> = Mutex::new(0.);
fn page_clock() -> f64 {
    *lock(&PAGE_CLOCK)
}
/// The first writer's clock: it waits at the gate, holding the event lock,
/// until the test releases it, then reads 10 s.
static HELD: std::sync::OnceLock<Arc<Gate>> = std::sync::OnceLock::new();
fn held_clock() -> f64 {
    HELD.get().unwrap().pass();
    10.
}

/// Session events read the page and the clock under the event lock: each
/// line carries the counters as they stood when it took the lock, and the
/// lines land in that order.
#[test]
fn session_events_bind_page_snapshots_in_line_order() {
    let path = CString::new(format!(
        "/private/tmp/rotorfs-host-events-{}.page",
        std::process::id()
    ))
    .unwrap();
    let _ = std::fs::remove_file(path.to_str().unwrap());
    let page = crate::telemetry::Writer::create(&path).unwrap();
    let mut session = [0; 16];
    let (mut read, mut written) = (0, 0);
    // SAFETY: the writer's live page and exclusive outputs.
    assert!(unsafe {
        crate::telemetry::snapshot(page.pointer(), &mut session, &mut read, &mut written)
    });
    let file = EventFile::new();
    let events = Arc::new(Events::new(duplicate(file.fd()).unwrap()));
    page.add_read(100);
    page.add_write(100);
    // The clock reads 12 s for this thread's line.
    *lock(&PAGE_CLOCK) = 12.;
    {
        let _armed = crate::clock_hooks::arm(page_clock, None);
        events.session(
            "session_connected",
            &[3; 16],
            &[9; 16],
            FINGERPRINT,
            true,
            "rdma",
            None,
            page.pointer(),
        );
    }
    page.add_read(100);
    page.add_write(100);
    let gate = Gate::armed();
    assert!(HELD.set(Arc::clone(&gate)).is_ok());
    let first = {
        let events = Arc::clone(&events);
        let page = page.pointer().expose_provenance();
        std::thread::spawn(move || {
            let _armed = crate::clock_hooks::arm(held_clock, None);
            events.session(
                "session_connected",
                &[3; 16],
                &[9; 16],
                FINGERPRINT,
                true,
                "rdma",
                None,
                ptr::with_exposed_provenance(page),
            );
        })
    };
    // The first writer holds the event lock, its snapshot taken.
    gate.wait_for_arrival();
    let second = {
        let events = Arc::clone(&events);
        let page = page.pointer().expose_provenance();
        std::thread::spawn(move || {
            events.session(
                "session_disconnected",
                &[3; 16],
                &[9; 16],
                FINGERPRINT,
                true,
                "rdma",
                None,
                ptr::with_exposed_provenance(page),
            );
        })
    };
    // The second writer comes to the lock, which the first holds, after
    // this thread's event and the first's. It reads the page only once it
    // holds the lock: after these counts.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(60);
    while events.arrivals.load(SeqCst) < 3 {
        assert!(
            std::time::Instant::now() < deadline,
            "the second writer did not come to the event lock within 60 s"
        );
        std::thread::sleep(std::time::Duration::from_millis(1));
    }
    page.add_read(100);
    page.add_write(100);
    gate.release();
    first.join().unwrap();
    second.join().unwrap();
    let text = file.text();
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines.len(), 3);
    let session = String::from_utf8(uuid(&session).to_vec()).unwrap();
    for line in &lines {
        assert!(line.contains(&format!("\"telemetrySessionID\":\"{session}\"")));
    }
    assert!(
        lines[0].contains("\"telemetryObservedAtNanoseconds\":12000000000,\"telemetrySessionID\"")
    );
    assert!(lines[0].ends_with("\"telemetryReadBytes\":100,\"telemetryWrittenBytes\":100}"));
    assert!(lines[1].starts_with("{\"event\":\"session_connected\""));
    assert!(
        lines[1].contains("\"telemetryObservedAtNanoseconds\":10000000000,\"telemetrySessionID\"")
    );
    assert!(lines[1].ends_with("\"telemetryReadBytes\":200,\"telemetryWrittenBytes\":200}"));
    assert!(lines[2].starts_with("{\"event\":\"session_disconnected\""));
    assert!(lines[2].ends_with("\"telemetryReadBytes\":300,\"telemetryWrittenBytes\":300}"));
    // No page, no telemetry fields.
    events.session(
        "session_connected",
        &[3; 16],
        &[9; 16],
        FINGERPRINT,
        true,
        "rdma",
        None,
        ptr::null(),
    );
    assert!(
        file.text()
            .lines()
            .last()
            .unwrap()
            .ends_with("\"linkClass\":null}")
    );
    drop(page);
    std::fs::remove_file(path.to_str().unwrap()).unwrap();
}

/// The channel adapters a lane and a bulk session call: readable counts
/// buffered bytes, closed looks past them, and both report the stop a
/// capture sets.
#[test]
fn channel_adapters_see_buffered_bytes_closure_and_stop() {
    // A deadline that only guards against a hang: a call that should end at
    // once ends long before it, with a result its expiry does not give.
    const GUARD: f64 = 60.;
    let (ours, theirs) = socket_pair();
    let channel = ServerChannel::new(
        ChannelIo::complete(&SOCKETS).unwrap(),
        Socket::new(ours, *FINGERPRINT)
            .linked(c"wifi")
            .into_channel(),
    );
    let mut theirs = UnixStream::from(theirs);
    assert_eq!(channel.link_class(), Some("wifi"));
    assert_eq!(channel.readable(0), 0);
    assert_eq!(channel.readable(1), 0);
    assert_eq!(channel.closed(), 0);
    assert_eq!(channel.check(), 0);
    theirs.write_all(b"x").unwrap();
    assert_eq!(channel.readable(0), 1);
    assert_eq!(channel.wait(), 0);
    assert_eq!(channel.closed(), 0);
    let mut byte = [0];
    assert_eq!(
        channel.read_full(byte.as_mut_ptr(), 1, seconds() + GUARD),
        0
    );
    assert_eq!(byte, *b"x");
    // A read that finds nothing ends at its deadline, and not before it.
    let started = seconds();
    assert_eq!(
        channel.read_full(byte.as_mut_ptr(), 1, started + 0.05),
        libc::ETIMEDOUT
    );
    assert!(seconds() >= started + 0.05);
    assert_eq!(channel.write_full(b"yz".as_ptr(), 2, seconds() + GUARD), 0);
    let mut two = [0; 2];
    theirs.read_exact(&mut two).unwrap();
    assert_eq!(&two, b"yz");
    assert_eq!(
        channel.write_full(b"yz".as_ptr(), 2, seconds() - 1.),
        libc::ETIMEDOUT
    );
    theirs.write_all(b"w").unwrap();
    // The peer ends its socket, which a child that is mid-spawn and holds a
    // copy of the descriptor cannot hold back, as it could a close alone.
    theirs.shutdown(std::net::Shutdown::Both).unwrap();
    drop(theirs);
    // Buffered bytes stay readable after the peer's end; closed sees it.
    assert_eq!(channel.readable(0), 1);
    assert_eq!(channel.closed(), libc::ECONNRESET);
    assert_eq!(
        channel.read_full(byte.as_mut_ptr(), 1, seconds() + GUARD),
        0
    );
    assert_eq!(
        channel.read_full(byte.as_mut_ptr(), 1, seconds() + GUARD),
        libc::ECONNRESET
    );
    channel.stop.store(1, SeqCst);
    assert_eq!(channel.readable(0), -1);
    assert_eq!(channel.wait(), -1);
    assert_eq!(channel.closed(), libc::EINTR);
    assert_eq!(channel.check(), libc::EINTR);
    assert_eq!(channel.finish(seconds() + GUARD), libc::EINTR);
    assert_eq!(
        channel.read_full(byte.as_mut_ptr(), 1, seconds() + GUARD),
        libc::EINTR
    );
    // SAFETY: the test's own channel, closed once.
    unsafe { close(Box::into_raw(Box::new(channel)).cast()) };
}

/// The interface a channel arrived over, as the route list reads it: the
/// name the host copies, and none when the host names none, or copies an
/// empty name or no NUL within IF_NAMESIZE bytes.
#[test]
fn a_channel_names_the_interface_it_arrived_over() {
    unsafe extern "C" fn empty(_: *mut c_void, out: *mut c_char) -> c_int {
        // SAFETY: the 16-byte output.
        unsafe { *out = 0 };
        0
    }
    unsafe extern "C" fn unterminated(_: *mut c_void, out: *mut c_char) -> c_int {
        // SAFETY: as above.
        unsafe { ptr::write_bytes(out, b'e', libc::IF_NAMESIZE) };
        0
    }
    let empty_table = ChannelTable {
        arrival_interface: Some(empty),
        ..SOCKETS
    };
    let unterminated_table = ChannelTable {
        arrival_interface: Some(unterminated),
        ..SOCKETS
    };
    let longest = c"bridge123456789";
    assert_eq!(longest.count_bytes(), libc::IF_NAMESIZE - 1);
    for (table, arrival, expected) in [
        (&SOCKETS, Some(c"en7"), Some(c"en7")),
        (&SOCKETS, Some(longest), Some(longest)),
        (&SOCKETS, None, None),
        (&empty_table, None, None),
        (&unterminated_table, None, None),
    ] {
        let socket = Socket::new(socket_pair().0, *FINGERPRINT);
        let socket = match arrival {
            Some(name) => socket.arriving(name),
            None => socket,
        };
        let channel =
            ServerChannel::new(ChannelIo::complete(table).unwrap(), socket.into_channel());
        let named = channel.arrival_interface();
        // SAFETY: arrival_interface returns a terminated name.
        let named = named
            .as_ref()
            .map(|name| unsafe { CStr::from_ptr(name.as_ptr()) });
        assert_eq!(named, expected);
        // SAFETY: the test's own channel, closed once.
        unsafe { close(Box::into_raw(Box::new(channel)).cast()) };
    }
}

/// The server's route-list effect answers for the channel the query
/// arrived on, through the interface that channel names. Over the made-up
/// devices "selected" (GID 0x11…) and "other" (0x22…): neither is the port
/// behind en7, a bridge could have carried the query through either, and a
/// channel that names no interface gets an empty list without the device
/// list being read, which no fixture would answer.
#[test]
fn the_route_list_is_the_one_for_the_channel_a_query_arrived_on() {
    for (arrival, devices, gids) in [
        (Some(c"en7"), true, &[][..]),
        (Some(c"bridge0"), true, &[[0x11; 16], [0x22; 16]][..]),
        (None, false, &[][..]),
    ] {
        let socket = Socket::new(socket_pair().0, *FINGERPRINT);
        let socket = match arrival {
            Some(name) => socket.arriving(name),
            None => socket,
        };
        let channel: *mut c_void = Box::into_raw(Box::new(ServerChannel::new(
            ChannelIo::complete(&SOCKETS).unwrap(),
            socket.into_channel(),
        )))
        .cast();
        let mut list = [0x5a; size_of::<protocol::TLShareRDMARouteListWire>()];
        let out = list.as_mut_ptr();
        // SAFETY: the test's live channel and one writable route-list record.
        let copy = || unsafe { channel_routes(channel, out) };
        let copied = if devices {
            crate::endpoint::tests::with_devices(0, copy)
        } else {
            copy()
        };
        assert_eq!(copied, 0, "{arrival:?}");
        let count = u32::from_be_bytes(list[8..12].try_into().unwrap()) as usize;
        assert_eq!(count, gids.len(), "{arrival:?}");
        for (index, gid) in gids.iter().enumerate() {
            assert_eq!(&list[16 + index * 16..32 + index * 16], gid);
        }
        // SAFETY: the test's own channel, closed once.
        unsafe { close(channel) };
    }
}

/// Every thread the server starts runs at the user-initiated class from its
/// first call: pthread_create does not inherit QoS.
#[test]
fn launched_threads_start_user_initiated() {
    unsafe extern "C" {
        fn qos_class_self() -> u32;
    }
    unsafe extern "C" fn record(observed: *mut c_void) -> *mut c_void {
        // SAFETY: the test's output, written before the join returns.
        unsafe { *observed.cast::<u32>() = qos_class_self() };
        ptr::null_mut()
    }
    let mut observed = 0_u32;
    let mut error = -1;
    // SAFETY: an output that outlives the joined thread.
    let thread = unsafe {
        launch(
            ptr::null_mut(),
            record,
            ptr::from_mut(&mut observed).cast(),
            &mut error,
        )
    };
    assert!(!thread.is_null() && error == 0);
    // SAFETY: the token launch returned, joined once.
    assert_eq!(unsafe { join(ptr::null_mut(), thread) }, 0);
    assert_eq!(observed, libc::qos_class_t::QOS_CLASS_USER_INITIATED as u32);
}

/// The phase line ends with the session's waits, after its other fields:
/// the takes and their time, the slot waits, and the rests by how each
/// ended, with the rests a missing signal let run their slice. Each wait
/// key appears once.
#[test]
fn the_phase_line_names_the_wait_fields() {
    let phases = crate::read_profile::ServerReadSnapshot {
        advised: 1,
        takes: 2,
        take_ns: 3,
        takes_parked: 4,
        slot_waits: 5,
        slot_wait_ns: 6,
        rests_watched: 7,
        rest_watched_ns: 8,
        rests_woken: 9,
        rest_woken_ns: 10,
        rests_slice: 11,
        rest_slice_ns: 12,
        rest_missed: 13,
        ..Default::default()
    };
    let line = phase_line("ordinary", &phases);
    assert!(
        line.ends_with(
            " helper_parts=0 advised=1 takes=2 take_ns=3 takes_parked=4 \
             slot_waits=5 slot_wait_ns=6 rests_watched=7 rest_watched_ns=8 \
             rests_woken=9 rest_woken_ns=10 rests_slice=11 rest_slice_ns=12 \
             rest_missed=13"
        ),
        "{line}"
    );
    // Each key once.
    let keys = [
        "takes=",
        "take_ns=",
        "slot_waits=",
        "rests_watched=",
        "rest_watched_ns=",
        "rests_woken=",
        "rest_woken_ns=",
        "rests_slice=",
        "rest_slice_ns=",
        "rest_missed=",
    ];
    for key in keys {
        assert_eq!(line.matches(&format!(" {key}")).count(), 1, "{key}");
    }
}

/// The read profile's lines name the fields a log reader parses, each field
/// carrying its own counter, and a lane's RDMA failure names its stage,
/// errno, request and lane.
#[test]
fn read_profile_and_failure_lines_keep_their_fields() {
    // Five reads, two of them batches, and seven engine failures.
    let reads = ReadCalls::new();
    for length in [40, 50, 60] {
        reads.record(length, 0);
    }
    reads.record(70, 5);
    reads.record(80, 6);
    for _ in 0..7 {
        reads.failures.fetch_add(1, Relaxed);
    }
    // The advice peak is the process's, which other tests raise.
    let line = reads.line();
    let peak = line
        .strip_prefix(
            "server_read_profile cumulative=1 successful_calls=5 \
             successful_payload_bytes=300 rdma_transfer_failures=7 \
             successful_batch_calls=2 successful_batch_entries=11 advice_peak=",
        )
        .unwrap_or_else(|| panic!("{line}"));
    assert!(peak.parse::<u32>().is_ok(), "{line}");
    // Every phase a value of its own, counted in the snapshot's field order.
    let phases = crate::read_profile::ServerReadSnapshot {
        operations: 1,
        failures: 2,
        entries: 3,
        bytes: 4,
        successful_bytes: 5,
        prepare_calls: 6,
        send_posts: 7,
        send_polls: 8,
        ack_polls: 9,
        total_ns: 10,
        prepare_ns: 11,
        post_ns: 12,
        send_poll_ns: 13,
        ack_poll_ns: 14,
        overhead_ns: 15,
        successors: 16,
        successors_ready: 17,
        successors_abandoned: 18,
        boundary_ns: 19,
        cold_first_post_ns: 20,
        helper_parts: 21,
        advised: 22,
        takes: 23,
        take_ns: 24,
        takes_parked: 25,
        slot_waits: 26,
        slot_wait_ns: 27,
        rests_watched: 28,
        rest_watched_ns: 29,
        rests_woken: 30,
        rest_woken_ns: 31,
        rests_slice: 32,
        rest_slice_ns: 33,
        rest_missed: 34,
    };
    assert_eq!(
        phase_line("batch", &phases),
        "server_read_profile cumulative=1 rdma_kind=batch operations=1 \
         failures=2 entries=3 payload_bytes=4 successful_payload_bytes=5 \
         prepare_calls=6 send_posts=7 send_polls=8 ack_polls=9 total_ns=10 \
         prepare_ns=11 post_ns=12 residual_send_poll_ns=13 ack_poll_ns=14 \
         overhead_ns=15 successors=16 successors_ready=17 \
         successors_abandoned=18 boundary_ns=19 cold_first_post_ns=20 \
         helper_parts=21 advised=22 takes=23 take_ns=24 takes_parked=25 \
         slot_waits=26 slot_wait_ns=27 rests_watched=28 rest_watched_ns=29 \
         rests_woken=30 rest_woken_ns=31 rests_slice=32 rest_slice_ns=33 \
         rest_missed=34"
    );
    let [calls, ordinary, batch] = profile_lines();
    assert!(calls.starts_with("server_read_profile cumulative=1 successful_calls="));
    assert!(
        ordinary.starts_with("server_read_profile cumulative=1 rdma_kind=ordinary operations=")
    );
    assert!(batch.starts_with("server_read_profile cumulative=1 rdma_kind=batch operations="));
    // A lane's failure, through its projection; a forced report follows a
    // disconnect.
    let tag = 0x5eed;
    let (events, _) = socket_pair();
    let host = test_host(tag, events, NO_FAULTS);
    let (ours, _theirs) = socket_pair();
    let channel = ServerChannel::new(host.channel, Socket::new(ours, *FINGERPRINT).into_channel());
    let projection = Projection {
        channel: &channel,
        host: &host,
        lane: 3,
    };
    let native = ptr::from_ref(&projection).cast_mut().cast();
    // SAFETY: the live projection and a static stage.
    unsafe { operation_read_failure(native, c"send_poll".as_ptr(), libc::ETIMEDOUT, 42) };
    host.report(true);
    let lines = logged(tag);
    assert_eq!(
        lines[0],
        (
            crate::server::RotorFSServerLogError,
            format!(
                "rdma_failure stage=send_poll errno={} request_id=42 lane=3",
                libc::ETIMEDOUT
            )
        )
    );
    let reported = &lines[lines.len() - 3..];
    assert!(
        reported
            .iter()
            .all(|(level, _)| *level == crate::server::RotorFSServerLogInfo)
    );
    assert!(
        reported[0]
            .1
            .starts_with("server_read_profile cumulative=1 successful_calls=")
    );
    assert!(reported[1].1.contains(" rdma_kind=ordinary "));
    assert!(reported[2].1.contains(" rdma_kind=batch "));
    // The injected status and the fastReads setting reach the host
    // with its context; without callbacks nothing is injected and the
    // setting is on.
    // SAFETY: the live projection.
    unsafe {
        assert_eq!(operation_injected_status(native, 7), 0);
        assert!(operation_fast_reads(native));
    }
    unsafe extern "C" fn injected(context: *mut c_void, operation: u32) -> c_int {
        assert_eq!(context.addr(), 0x1e57);
        if operation == 7 { libc::ENOSPC } else { 0 }
    }
    unsafe extern "C" fn fast_reads_off(context: *mut c_void) -> bool {
        assert_eq!(context.addr(), 0x1e57);
        false
    }
    let (events, _) = socket_pair();
    let mut faulted = test_host(
        0x1e57,
        events,
        Faults {
            injected_status: Some(injected),
        },
    );
    faulted.fast_reads = Some(fast_reads_off);
    let projection = Projection {
        channel: &channel,
        host: &faulted,
        lane: 0,
    };
    let native = ptr::from_ref(&projection).cast_mut().cast();
    // SAFETY: the live projection.
    unsafe {
        assert_eq!(operation_injected_status(native, 7), libc::ENOSPC);
        assert_eq!(operation_injected_status(native, 8), 0);
        assert!(!operation_fast_reads(native));
    }
    // SAFETY: the test's own channel, closed once.
    unsafe { close(Box::into_raw(Box::new(channel)).cast()) };
}

pub(in crate::server) fn peer(index: u8) -> Peer {
    let mut trust = [0; 16];
    trust[0] = index + 1;
    Peer {
        trust,
        fingerprint: [b'a' + index; 64],
        device: [0; 64],
    }
}
/// A configuration over `root`, the event file, the control descriptor and
/// the socketpair channel table.
pub(in crate::server) fn config(
    root: &OwnedFd,
    events: &EventFile,
    control: &OwnedFd,
    peers: &[Peer],
) -> HostConfig {
    HostConfig {
        root: root.as_raw_fd(),
        share: [8; 16],
        name: c"Host Test".as_ptr(),
        read_only: false,
        address: c"127.0.0.1".as_ptr(),
        port: 19820,
        peers: peers.as_ptr(),
        peer_count: peers.len(),
        telemetry: ptr::null(),
        events: events.fd(),
        control: control.as_raw_fd(),
        channel: &SOCKETS,
        context: ptr::null_mut(),
        log: None,
        fast_reads: None,
        faults: NO_FAULTS,
    }
}
pub(in crate::server) fn temporary_root() -> OwnedFd {
    std::fs::File::open("/private/tmp").unwrap().into()
}

/// An incomplete configuration is refused before anything starts.
#[test]
fn create_refuses_an_incomplete_configuration() {
    let root = temporary_root();
    let events = EventFile::new();
    let (control, _) = socket_pair();
    let peers = [peer(0)];
    let table = ChannelTable {
        peer_certificate: None,
        ..SOCKETS
    };
    let long = CString::new(vec![b'n'; 65]).unwrap();
    let too_many: Vec<Peer> = (0..=crate::server::TLShareMaximumAuthorizedPeers as u8)
        .map(|_| peer(0))
        .collect();
    let mut bad_peer = peer(0);
    bad_peer.trust = [0; 16];
    type Change<'a> = &'a dyn Fn(&mut HostConfig);
    let cases: [(Change, c_int); 10] = [
        (&|config| config.channel = ptr::null(), libc::EINVAL),
        (&|config| config.channel = &table, libc::EINVAL),
        (&|config| config.name = c"".as_ptr(), libc::EINVAL),
        (&|config| config.name = long.as_ptr(), libc::EINVAL),
        (&|config| config.address = ptr::null(), libc::EINVAL),
        (&|config| config.port = 0, libc::EINVAL),
        (
            &|config| {
                config.peers = too_many.as_ptr();
                config.peer_count = too_many.len();
            },
            libc::EINVAL,
        ),
        (
            &|config| config.peers = ptr::from_ref(&bad_peer),
            libc::EINVAL,
        ),
        (&|config| config.root = -1, libc::EBADF),
        (&|config| config.events = -1, libc::EBADF),
    ];
    for (change, expected) in cases {
        let mut config = config(&root, &events, &control, &peers);
        change(&mut config);
        let mut error = 0;
        // SAFETY: a configuration whose pointers are live or null.
        let server = unsafe { RotorFSServerCreate(&config, &mut error) };
        assert!(server.is_null());
        assert_eq!(error, expected);
    }
    let mut error = 0;
    // SAFETY: a null configuration and a writable output.
    assert!(unsafe { RotorFSServerCreate(ptr::null(), &mut error) }.is_null());
    assert_eq!(error, libc::EINVAL);
    assert!(events.text().is_empty());
}

/// The bytes `socket` holds unread.
fn unread(socket: &OwnedFd) -> c_int {
    let mut count: c_int = 0;
    // SAFETY: a live socket and an exclusive output word.
    let asked = unsafe { libc::ioctl(socket.as_raw_fd(), libc::FIONREAD, &mut count) };
    assert_eq!(asked, 0);
    count
}

/// The control loop applies each 188-byte record from the control descriptor
/// and answers on the event descriptor after share_ready; destroy stops it.
#[test]
fn control_records_arrive_on_the_control_descriptor() {
    // Only a guard against a hang: the control loop's thread takes each part
    // of the record in its own time.
    const GUARD: f64 = 60.;
    let root = temporary_root();
    let events = EventFile::new();
    let (control, ours) = socket_pair();
    let peers = [peer(0)];
    let config = config(&root, &events, &control, &peers);
    let mut error = 0;
    // SAFETY: a complete configuration.
    let server = unsafe { RotorFSServerCreate(&config, &mut error) };
    assert!(!server.is_null() && error == 0);
    let ready =
        "{\"event\":\"share_ready\",\"shareID\":\"08080808-0808-0808-0808-080808080808\"}\n";
    assert_eq!(events.text(), ready);
    let mut wire = control_wire(
        protocol::TLShareServerControlAddTrustedPeer as u64,
        &[b'c'; 64],
    );
    wire[28..44].fill(8);
    wire[124..132].copy_from_slice(b"rdma_en5");
    let mut ours = UnixStream::from(ours);
    // The record arrives in two writes, which the loop joins. The second
    // goes once the loop has read the first: the server reads its own
    // duplicate of `control`, which then holds nothing unread. In the
    // library's tests a record has an hour to arrive whole, so the second
    // comes in time however late this thread sends it.
    ours.write_all(&wire[..100]).unwrap();
    let deadline = seconds() + GUARD;
    while unread(&control) != 0 {
        assert!(
            seconds() < deadline,
            "the control loop did not read the record's first part within {GUARD} s"
        );
        std::thread::sleep(std::time::Duration::from_millis(1));
    }
    drop(control);
    ours.write_all(&wire[100..]).unwrap();
    let deadline = seconds() + GUARD;
    while events.text().lines().count() < 2 {
        assert!(
            seconds() < deadline,
            "the control result did not arrive within {GUARD} s"
        );
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
    let text = events.text();
    assert_eq!(
        text.lines().nth(1).unwrap(),
        format!(
            "{{\"event\":\"control_result\",\"requestID\":\"00000000-0000-0000-0000-000000000007\",\
             \"command\":{},\"success\":true,\"shareID\":\"08080808-0808-0808-0808-080808080808\",\
             \"trustID\":\"22222222-2222-2222-2222-222222222222\",\"clientFingerprint\":\"{}\",\
             \"access\":\"read_write\",\"runtimeTransport\":null}}",
            protocol::TLShareServerControlAddTrustedPeer,
            "c".repeat(64)
        )
    );
    // SAFETY: the test's server, destroyed once, raced by nothing.
    assert_eq!(unsafe { RotorFSServerDestroy(server) }, 0);
    // The loop is gone, and the server with it: the server's duplicate of
    // `control`, the last, is closed, so no record can reach the loop.
    crate::child_process::await_end(&ours, "the control descriptor after destroy");
    assert_eq!(ours.read(&mut [0; 1]).unwrap(), 0);
    assert_eq!(events.text().lines().count(), 2);
}

/// The host's stream reaches the journal through RotorFSServerNoteChanges,
/// and RotorFSServerChangesWanted tells the host when to run it: a server
/// nobody polled wants no stream, and a poll before one runs answers Reset
/// and wants one. A start resets the journal, a batch journals the
/// directory where a name appeared, and a stop refuses polls.
#[test]
fn stream_events_reach_the_change_journal() {
    use crate::server::changes::Poll;
    let mut template = b"/private/tmp/rotorfs-host-changes.XXXXXX\0".to_vec();
    // SAFETY: a writable terminated template.
    assert!(!unsafe { libc::mkdtemp(template.as_mut_ptr().cast()) }.is_null());
    template.pop();
    let folder = std::path::PathBuf::from(std::ffi::OsStr::from_bytes(&template));
    std::fs::create_dir(folder.join("sub")).unwrap();
    let sub = std::fs::metadata(folder.join("sub")).unwrap().ino();
    let root: OwnedFd = std::fs::File::open(&folder).unwrap().into();
    let events = EventFile::new();
    let (control, _) = socket_pair();
    let config = config(&root, &events, &control, &[]);
    let mut error = 0;
    // SAFETY: a complete configuration.
    let server = unsafe { RotorFSServerCreate(&config, &mut error) };
    assert!(!server.is_null() && error == 0);
    // SAFETY: the test's live server.
    let journal = unsafe { &(*server).changes };
    // SAFETY: the test's live server.
    assert!(!unsafe { RotorFSServerChangesWanted(server) });
    assert!(matches!(
        journal.poll(0, 0, seconds()),
        Ok(Poll::Reset { .. })
    ));
    // SAFETY: the test's live server.
    assert!(unsafe { RotorFSServerChangesWanted(server) });
    // SAFETY: the test's live server; no events.
    unsafe { RotorFSServerNoteChanges(server, ptr::null(), 0, true) };
    let Ok(Poll::Reset {
        journal: id,
        cursor,
    }) = journal.poll(0, 0, seconds())
    else {
        panic!("a started journal answers a first poll with Reset");
    };
    let path = CString::new(folder.join("sub/new").as_os_str().as_bytes()).unwrap();
    let batch = [
        Change {
            path: path.as_ptr(),
            flags: 0x1_0100,
        },
        Change {
            path: path.as_ptr(),
            flags: 0x1_1000,
        },
    ];
    // SAFETY: the test's live server and two events whose paths outlive the
    // call.
    unsafe { RotorFSServerNoteChanges(server, batch.as_ptr(), batch.len(), true) };
    assert_eq!(
        journal.poll(id, cursor, seconds()),
        Ok(Poll::Changes {
            journal: id,
            cursor: cursor + 1,
            entries: vec![(sub, 0, Vec::new())],
        })
    );
    // SAFETY: the test's live server; no events.
    unsafe { RotorFSServerNoteChanges(server, ptr::null(), 0, false) };
    assert_eq!(journal.poll(id, cursor + 1, seconds()), Err(libc::ENOTSUP));
    // SAFETY: the test's server, destroyed once, raced by nothing.
    assert_eq!(unsafe { RotorFSServerDestroy(server) }, 0);
    std::fs::remove_dir_all(&folder).unwrap();
}
