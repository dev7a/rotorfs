//! The share server as a host runs it (Core/RotorFSCore.h): the
//! typed configuration a host fills, the accepted channels it reaches through
//! the host's channel table (channel.rs), and the server's own effects. Every
//! thread the server starts sets the user-initiated class as its first call.
//! The event lines, the read profile and the 188-byte control records keep
//! the contracts the Agent's supervisor and the read-profile diagnostics parse.
use super::{
    owner::Server,
    platform::{Channel, Io, Thread, Transport},
};
use crate::{
    channel::{ChannelIo, ChannelTable, STOP_POLL_MILLISECONDS, milliseconds, nonzero},
    protocol, server_operations,
};
use errno::errno;
use std::{
    ffi::{CStr, CString, c_char, c_int, c_void},
    io::Write as _,
    os::fd::{AsRawFd, FromRawFd, OwnedFd},
    ptr, slice,
    sync::{
        Arc, Mutex, MutexGuard,
        atomic::{
            AtomicBool, AtomicI32, AtomicU64,
            Ordering::{Relaxed, SeqCst},
        },
    },
};

/// RotorFSServerPeer: one trusted peer the server starts with.
#[repr(C)]
pub struct Peer {
    pub trust: [u8; 16],
    pub fingerprint: [u8; 64],
    pub device: [u8; protocol::TLShareRDMADeviceBytes as usize],
}
/// RotorFSServerFaults: the faults a host injects. A production host leaves
/// them zeroed.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Faults {
    pub injected_status: Option<unsafe extern "C" fn(*mut c_void, u32) -> c_int>,
}
/// RotorFSServerHostConfig: one share server as its host configures it.
#[repr(C)]
pub struct HostConfig {
    pub root: c_int,
    pub share: [u8; 16],
    pub name: *const c_char,
    pub read_only: bool,
    pub address: *const c_char,
    pub port: u16,
    pub peers: *const Peer,
    pub peer_count: usize,
    pub telemetry: *const c_char,
    pub events: c_int,
    pub control: c_int,
    pub channel: *const ChannelTable,
    pub context: *mut c_void,
    pub log: Option<unsafe extern "C" fn(*mut c_void, c_int, *const c_char)>,
    pub fast_reads: Option<unsafe extern "C" fn(*mut c_void) -> bool>,
    pub faults: Faults,
}
/// RotorFSServerChange: one event of the share's FSEvents stream.
#[repr(C)]
pub struct Change {
    pub path: *const c_char,
    pub flags: u32,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}
/// The raw monotonic clock, in seconds, as `crate::control::monotonic` reads
/// it.
pub(super) fn seconds() -> f64 {
    let mut value = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: an exclusive output record.
    unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC_RAW, &mut value) };
    value.tv_sec as f64 + value.tv_nsec as f64 / 1e9
}
/// The raw monotonic clock in nanoseconds, or None when it reads no
/// positive time.
fn nanoseconds() -> Option<u64> {
    let mut value = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: an exclusive output record.
    if unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC_RAW, &mut value) } != 0
        || value.tv_sec < 0
        || !(0..1_000_000_000).contains(&value.tv_nsec)
    {
        return None;
    }
    (value.tv_sec as u64)
        .checked_mul(1_000_000_000)?
        .checked_add(value.tv_nsec as u64)
        .filter(|nanoseconds| *nanoseconds > 0)
}

/// One accepted channel as the owner holds it: the host's channel, the
/// table that reaches it, and the flag a capture sets before cancelling it.
pub(super) struct ServerChannel {
    io: ChannelIo,
    handle: *mut c_void,
    stop: AtomicI32,
}
impl ServerChannel {
    pub(super) fn new(io: ChannelIo, handle: *mut c_void) -> Self {
        Self {
            io,
            handle,
            stop: AtomicI32::new(0),
        }
    }
    fn stopped(&self) -> bool {
        self.stop.load(SeqCst) != 0
    }
    /// Fills `bytes` before `deadline`, as ChannelIo::read_full does, until
    /// a capture stops the channel.
    fn read_full(&self, bytes: *mut u8, length: usize, deadline: f64) -> c_int {
        self.io
            .read_full(self.handle, bytes, length, deadline, &self.stop)
    }
    /// Writes `bytes` whole in one call that ends by `deadline`; only a
    /// cancellation interrupts it sooner.
    fn write_full(&self, bytes: *const u8, length: usize, deadline: f64) -> c_int {
        self.io.write_full(self.handle, bytes, length, deadline)
    }
    fn finish(&self, deadline: f64) -> c_int {
        if self.stopped() {
            return libc::EINTR;
        }
        let remaining = deadline - seconds();
        if remaining <= 0. {
            return libc::ETIMEDOUT;
        }
        // SAFETY: the host's retained channel.
        unsafe { (self.io.finish)(self.handle, milliseconds(remaining, c_int::MAX)) }
    }
    /// 1 when a request can be read (buffered bytes count, even after EOF),
    /// 0 after `milliseconds`, -1 once stopped or closed.
    fn readable(&self, milliseconds: c_int) -> c_int {
        if self.stopped() {
            return -1;
        }
        // SAFETY: the host's retained channel.
        match unsafe { (self.io.wait_readable)(self.handle, milliseconds) } {
            ready if ready < 0 => -1,
            ready => ready,
        }
    }
    /// Sleeps until a request can be read: 0, or -1 once stopped or closed.
    fn wait(&self) -> c_int {
        loop {
            match self.readable(STOP_POLL_MILLISECONDS) {
                0 => {}
                ready if ready > 0 => return 0,
                _ => return -1,
            }
        }
    }
    /// 0 while open and not stopped; EINTR once stopped; the channel's errno
    /// or ECONNRESET once closed, even behind buffered bytes.
    fn closed(&self) -> c_int {
        if self.stopped() {
            return libc::EINTR;
        }
        // SAFETY: the host's retained channel; the probe consumes nothing.
        unsafe { (self.io.peer_closed)(self.handle) }
    }
    /// A proof wait's liveness check: 0, EINTR once stopped, or the
    /// channel's errno.
    fn check(&self) -> c_int {
        self.io.check(self.handle, &self.stop)
    }
    /// The name of the local interface the host saw the channel arrive
    /// over, terminated, or None when it names none.
    pub(super) fn arrival_interface(&self) -> Option<[c_char; libc::IF_NAMESIZE]> {
        let mut name = [0; libc::IF_NAMESIZE];
        // SAFETY: the host's retained channel and an exclusive output of
        // IF_NAMESIZE bytes.
        if unsafe { (self.io.arrival_interface)(self.handle, name.as_mut_ptr()) } != 0 {
            return None;
        }
        let end = name.iter().position(|&b| b == 0)?;
        (end > 0).then_some(name)
    }
    /// The link the host saw the channel arrive on, as the events name it.
    fn link_class(&self) -> Option<&'static str> {
        // SAFETY: the host's retained channel.
        let class = unsafe { (self.io.link_class)(self.handle) };
        if class.is_null() {
            return None;
        }
        // SAFETY: the host's static terminated name.
        match unsafe { CStr::from_ptr(class) }.to_bytes() {
            b"ethernet" => Some("ethernet"),
            b"wifi" => Some("wifi"),
            b"thunderbolt" => Some("thunderbolt"),
            _ => None,
        }
    }
}

/// A capture's own retain of a channel, which outlives the owner's.
struct Retained {
    cancel: unsafe extern "C" fn(*mut c_void),
    release: unsafe extern "C" fn(*mut c_void),
    handle: *mut c_void,
}

/// The event lines on the host's event descriptor, one writer at a time.
pub(super) struct Events {
    descriptor: OwnedFd,
    lock: Mutex<()>,
    /// The session events that came to the event lock, each counted as it
    /// is about to take it.
    #[cfg(test)]
    arrivals: std::sync::atomic::AtomicUsize,
}
impl Events {
    pub(super) fn new(descriptor: OwnedFd) -> Self {
        Self {
            descriptor,
            lock: Mutex::new(()),
            #[cfg(test)]
            arrivals: std::sync::atomic::AtomicUsize::new(0),
        }
    }
    /// Writes one whole line; the caller holds the event lock. A reader that
    /// went away loses the line.
    fn emit(&self, _: &MutexGuard<'_, ()>, line: &[u8]) {
        let mut done = 0;
        while done < line.len() {
            // SAFETY: the owned descriptor and the line's initialized rest.
            let count = unsafe {
                libc::write(
                    self.descriptor.as_raw_fd(),
                    line[done..].as_ptr().cast(),
                    line.len() - done,
                )
            };
            if count < 0 && errno().0 == libc::EINTR {
                continue;
            }
            if count <= 0 {
                return;
            }
            done += count as usize;
        }
    }
    fn write(&self, line: &[u8]) {
        let guard = lock(&self.lock);
        self.emit(&guard, line);
    }
    /// A session event. The page's session and counters, and the clock, are
    /// read under the event lock, so the lines carry them in line order.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn session(
        &self,
        event: &str,
        share: &[u8; 16],
        trust: &[u8; 16],
        fingerprint: &[u8; 64],
        writable: bool,
        transport: &str,
        link: Option<&str>,
        page: *const crate::telemetry::Page,
    ) {
        #[cfg(test)]
        self.arrivals.fetch_add(1, SeqCst);
        let guard = lock(&self.lock);
        let mut session = [0; 16];
        let (mut read, mut written) = (0, 0);
        // SAFETY: the server's live page, or null; exclusive outputs.
        let telemetry =
            unsafe { crate::telemetry::snapshot(page, &mut session, &mut read, &mut written) }
                .then(nanoseconds)
                .flatten()
                .map(|observed| Telemetry {
                    observed,
                    session,
                    read,
                    written,
                });
        let line = session_line(
            event,
            share,
            trust,
            fingerprint,
            writable,
            transport,
            link,
            telemetry,
        );
        self.emit(&guard, &line);
    }
}

/// A page's session and counters, and when the clock read them.
pub(super) struct Telemetry {
    pub(super) observed: u64,
    pub(super) session: [u8; 16],
    pub(super) read: u64,
    pub(super) written: u64,
}
/// The lowercase text of a 16-byte identifier (uuid_unparse_lower).
pub(crate) fn uuid(bytes: &[u8; 16]) -> [u8; 36] {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut text = [b'-'; 36];
    let mut at = 0;
    for (index, byte) in bytes.iter().enumerate() {
        if matches!(index, 4 | 6 | 8 | 10) {
            at += 1;
        }
        text[at] = HEX[(byte >> 4) as usize];
        text[at + 1] = HEX[(byte & 15) as usize];
        at += 2;
    }
    text
}
/// The text a terminated record field holds: its bytes before the first NUL.
fn terminated(bytes: &[u8]) -> &[u8] {
    &bytes[..bytes.iter().position(|b| *b == 0).unwrap_or(bytes.len())]
}
fn access(writable: bool) -> &'static str {
    if writable { "read_write" } else { "read_only" }
}
pub(super) fn ready_line(share: &[u8; 16]) -> Vec<u8> {
    let mut line = Vec::with_capacity(72);
    line.extend_from_slice(b"{\"event\":\"share_ready\",\"shareID\":\"");
    line.extend_from_slice(&uuid(share));
    line.extend_from_slice(b"\"}\n");
    line
}
#[allow(clippy::too_many_arguments)]
pub(super) fn session_line(
    event: &str,
    share: &[u8; 16],
    trust: &[u8; 16],
    fingerprint: &[u8; 64],
    writable: bool,
    transport: &str,
    link: Option<&str>,
    telemetry: Option<Telemetry>,
) -> Vec<u8> {
    let mut line = Vec::with_capacity(512);
    line.extend_from_slice(b"{\"event\":\"");
    line.extend_from_slice(event.as_bytes());
    line.extend_from_slice(b"\",\"shareID\":\"");
    line.extend_from_slice(&uuid(share));
    line.extend_from_slice(b"\",\"trustID\":\"");
    line.extend_from_slice(&uuid(trust));
    line.extend_from_slice(b"\",\"clientFingerprint\":\"");
    line.extend_from_slice(terminated(fingerprint));
    line.extend_from_slice(b"\",\"access\":\"");
    line.extend_from_slice(access(writable).as_bytes());
    line.extend_from_slice(b"\",\"runtimeTransport\":\"");
    line.extend_from_slice(transport.as_bytes());
    line.extend_from_slice(b"\",\"linkClass\":");
    match link {
        Some(link) => {
            line.push(b'"');
            line.extend_from_slice(link.as_bytes());
            line.push(b'"');
        }
        None => line.extend_from_slice(b"null"),
    }
    if let Some(t) = telemetry {
        // Writing into a vector cannot fail.
        let _ = write!(
            line,
            ",\"telemetryObservedAtNanoseconds\":{},\"telemetrySessionID\":\"",
            t.observed
        );
        line.extend_from_slice(&uuid(&t.session));
        let _ = write!(
            line,
            "\",\"telemetryReadBytes\":{},\"telemetryWrittenBytes\":{}",
            t.read, t.written
        );
    }
    line.extend_from_slice(b"}\n");
    line
}
/// What a control result's code says, in the supervisor's words.
fn control_message(code: &[u8]) -> &'static str {
    match code {
        b"invalid_request" => "The control request is invalid.",
        b"wrong_share" => "The request identifies a different share.",
        b"not_connected" => "No matching authenticated session is active.",
        b"not_authorized" => "The trust identity is not authorized for this share.",
        b"registry_full" => "The trusted-peer registry is full.",
        b"peer_busy" => "The trusted peer is still being removed.",
        b"timeout" => "The target session did not stop before the deadline.",
        b"wait_failed" => "Waiting for the target session failed.",
        b"join_failed" => "Joining the target session worker failed.",
        b"cancel_failed" => "The target session cancellation handle could not be owned.",
        _ => "The target session could not be invalidated.",
    }
}
/// The result of the control request `wire` (TLShareServerControlRequestWire): its
/// own request, share and trust identifiers, its fingerprint when that is
/// 64 hexadecimal digits, and the session's access and transport.
pub(super) fn control_line(
    wire: &[u8; 188],
    error: Option<&CStr>,
    writable: bool,
    transport: Option<&str>,
) -> Vec<u8> {
    let identifier = |at: usize| -> [u8; 16] { wire[at..at + 16].try_into().unwrap() };
    let command = u32::from_be_bytes(wire[8..12].try_into().unwrap());
    let fingerprint = &wire[60..124];
    let mut line = Vec::with_capacity(512);
    line.extend_from_slice(b"{\"event\":\"control_result\",\"requestID\":\"");
    line.extend_from_slice(&uuid(&identifier(12)));
    // Writing into a vector cannot fail.
    let _ = write!(
        line,
        "\",\"command\":{command},\"success\":{}",
        error.is_none()
    );
    if let Some(code) = error {
        line.extend_from_slice(b",\"code\":\"");
        line.extend_from_slice(code.to_bytes());
        line.extend_from_slice(b"\",\"message\":\"");
        line.extend_from_slice(control_message(code.to_bytes()).as_bytes());
        line.push(b'"');
    }
    line.extend_from_slice(b",\"shareID\":\"");
    line.extend_from_slice(&uuid(&identifier(28)));
    line.extend_from_slice(b"\",\"trustID\":\"");
    line.extend_from_slice(&uuid(&identifier(44)));
    line.extend_from_slice(b"\",\"clientFingerprint\":\"");
    if fingerprint.iter().all(u8::is_ascii_hexdigit) {
        line.extend_from_slice(fingerprint);
    }
    line.extend_from_slice(b"\",\"access\":\"");
    line.extend_from_slice(access(writable).as_bytes());
    line.extend_from_slice(b"\",\"runtimeTransport\":");
    match transport {
        Some(transport) => {
            line.push(b'"');
            line.extend_from_slice(transport.as_bytes());
            line.push(b'"');
        }
        None => line.extend_from_slice(b"null"),
    }
    line.extend_from_slice(b"}\n");
    line
}

/// Process-cumulative read diagnostics, with traffic samples limited to one
/// per second and additional snapshots on disconnect and teardown.
/// Successful payload is counted after complete TCP sends or the final
/// validated RDMA ACK; empty reads count as calls; one ReadBatch counts as
/// one call, with its admitted entry count reported separately. The failure
/// field covers the RDMA read engine only, not preflight, control or TCP
/// errors. Fields are independent relaxed snapshots. This is not wire-byte
/// accounting: headers, retries and failed partial bytes are excluded.
struct ReadCalls {
    calls: AtomicU64,
    bytes: AtomicU64,
    failures: AtomicU64,
    batch_calls: AtomicU64,
    batch_entries: AtomicU64,
}
impl ReadCalls {
    const fn new() -> Self {
        Self {
            calls: AtomicU64::new(0),
            bytes: AtomicU64::new(0),
            failures: AtomicU64::new(0),
            batch_calls: AtomicU64::new(0),
            batch_entries: AtomicU64::new(0),
        }
    }
    /// One successful read of `length` payload bytes; a batch also counts
    /// its admitted `entries`.
    fn record(&self, length: u64, entries: u32) {
        self.calls.fetch_add(1, Relaxed);
        self.bytes.fetch_add(length, Relaxed);
        if entries != 0 {
            self.batch_calls.fetch_add(1, Relaxed);
            self.batch_entries.fetch_add(entries as u64, Relaxed);
        }
    }
    /// The read profile's cumulative line.
    fn line(&self) -> String {
        format!(
            "server_read_profile cumulative=1 successful_calls={} \
             successful_payload_bytes={} rdma_transfer_failures={} \
             successful_batch_calls={} successful_batch_entries={} \
             advice_peak={}",
            self.calls.load(Relaxed),
            self.bytes.load(Relaxed),
            self.failures.load(Relaxed),
            self.batch_calls.load(Relaxed),
            self.batch_entries.load(Relaxed),
            crate::read_advice::peak(),
        )
    }
}
static READS: ReadCalls = ReadCalls::new();
static LAST_SECOND: AtomicU64 = AtomicU64::new(0);

/// The read profile's line for one kind of RDMA read: the engine's phases.
fn phase_line(name: &str, p: &crate::read_profile::ServerReadSnapshot) -> String {
    format!(
        "server_read_profile cumulative=1 rdma_kind={name} \
         operations={} failures={} entries={} \
         payload_bytes={} successful_payload_bytes={} \
         prepare_calls={} send_posts={} \
         send_polls={} ack_polls={} total_ns={} \
         prepare_ns={} post_ns={} residual_send_poll_ns={} \
         ack_poll_ns={} overhead_ns={} successors={} \
         successors_ready={} successors_abandoned={} \
         boundary_ns={} cold_first_post_ns={} helper_parts={} advised={} \
         takes={} take_ns={} takes_parked={} slot_waits={} \
         slot_wait_ns={} rests_watched={} rest_watched_ns={} \
         rests_woken={} rest_woken_ns={} rests_slice={} \
         rest_slice_ns={} rest_missed={}",
        p.operations,
        p.failures,
        p.entries,
        p.bytes,
        p.successful_bytes,
        p.prepare_calls,
        p.send_posts,
        p.send_polls,
        p.ack_polls,
        p.total_ns,
        p.prepare_ns,
        p.post_ns,
        p.send_poll_ns,
        p.ack_poll_ns,
        p.overhead_ns,
        p.successors,
        p.successors_ready,
        p.successors_abandoned,
        p.boundary_ns,
        p.cold_first_post_ns,
        p.helper_parts,
        p.advised,
        p.takes,
        p.take_ns,
        p.takes_parked,
        p.slot_waits,
        p.slot_wait_ns,
        p.rests_watched,
        p.rest_watched_ns,
        p.rests_woken,
        p.rest_woken_ns,
        p.rests_slice,
        p.rest_slice_ns,
        p.rest_missed,
    )
}
/// The read profile's lines (server_read_profile): the cumulative calls, then
/// the RDMA engine's phases for ordinary reads and for batches.
pub(super) fn profile_lines() -> [String; 3] {
    let phases = crate::read_profile::server_snapshot();
    [
        READS.line(),
        phase_line("ordinary", &phases.ordinary),
        phase_line("batch", &phases.batch),
    ]
}

/// The server's host: its channel table, its callbacks and their context,
/// the faults it injects, its event lines and its control records.
pub(super) struct Host {
    channel: ChannelIo,
    context: *mut c_void,
    log: Option<unsafe extern "C" fn(*mut c_void, c_int, *const c_char)>,
    fast_reads: Option<unsafe extern "C" fn(*mut c_void) -> bool>,
    faults: Faults,
    events: Events,
    control: OwnedFd,
    control_stop: AtomicBool,
    control_thread: Mutex<Option<Thread>>,
}
/// The transport a session's events name.
fn transport_name(tcp: bool) -> &'static str {
    if tcp { "authenticated_tcp" } else { "rdma" }
}
impl Host {
    /// One line to the host's log. Lines carry fixed stages and numbers
    /// only: never paths, GIDs, fingerprints, credentials or payloads.
    fn log(&self, level: c_int, line: &str) {
        let Some(log) = self.log else {
            return;
        };
        if let Ok(line) = CString::new(line) {
            // SAFETY: the host's callback and context, and a terminated line
            // lent for the call.
            unsafe { log(self.context, level, line.as_ptr()) };
        }
    }
    /// The read profile's lines, once a second unless forced.
    fn report(&self, force: bool) {
        let mut value = libc::timespec {
            tv_sec: 0,
            tv_nsec: 0,
        };
        // SAFETY: an exclusive output record.
        unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC_RAW, &mut value) };
        let second = value.tv_sec.max(0) as u64;
        let previous = LAST_SECOND.load(Relaxed);
        if !force
            && (previous >= second
                || LAST_SECOND
                    .compare_exchange(previous, second, Relaxed, Relaxed)
                    .is_err())
        {
            return;
        }
        for line in profile_lines() {
            self.log(super::RotorFSServerLogInfo, &line);
        }
    }
}
/// The host of a server RotorFSServerCreate made.
fn host(server: &Server) -> &Host {
    // SAFETY: a created server's native context is its Host, which it
    // releases only once the server is dropped.
    unsafe { &*server.native.cast::<Host>() }
}

/// A connection's projection: its channel, the host whose callbacks its
/// operations reach, and the lane it serves.
struct Projection {
    channel: *const ServerChannel,
    host: *const Host,
    lane: u32,
}
/// # Safety
/// `native` is a live projection whose channel and host outlive the call.
unsafe fn projected<'a>(native: *mut c_void) -> (&'a ServerChannel, &'a Host, u32) {
    // SAFETY: the caller's live projection, channel and host.
    unsafe {
        let projection = &*native.cast::<Projection>();
        (&*projection.channel, &*projection.host, projection.lane)
    }
}
unsafe extern "C" fn operation_read(
    native: *mut c_void,
    bytes: *mut u8,
    length: usize,
    deadline: f64,
) -> c_int {
    // SAFETY: the connection's live projection.
    unsafe { projected(native) }
        .0
        .read_full(bytes, length, deadline)
}
unsafe extern "C" fn operation_write(
    native: *mut c_void,
    bytes: *const u8,
    length: usize,
    deadline: f64,
) -> c_int {
    // SAFETY: the connection's live projection.
    unsafe { projected(native) }
        .0
        .write_full(bytes, length, deadline)
}
unsafe extern "C" fn operation_finish(native: *mut c_void, deadline: f64) -> c_int {
    // SAFETY: the connection's live projection.
    unsafe { projected(native) }.0.finish(deadline)
}
unsafe extern "C" fn operation_wait(native: *mut c_void) -> c_int {
    // SAFETY: the connection's live projection.
    unsafe { projected(native) }.0.wait()
}
unsafe extern "C" fn operation_readable(native: *mut c_void, milliseconds: c_int) -> c_int {
    // SAFETY: the connection's live projection.
    unsafe { projected(native) }.0.readable(milliseconds)
}
unsafe extern "C" fn operation_closed(native: *mut c_void) -> c_int {
    // SAFETY: the connection's live projection.
    unsafe { projected(native) }.0.closed()
}
unsafe extern "C" fn operation_stopped(native: *mut c_void) -> bool {
    // SAFETY: the connection's live projection.
    unsafe { projected(native) }.0.stopped()
}
unsafe extern "C" fn operation_read_failure(
    native: *mut c_void,
    stage: *const c_char,
    error: c_int,
    request: u64,
) {
    // SAFETY: the connection's live projection.
    let (_, host, lane) = unsafe { projected(native) };
    READS.failures.fetch_add(1, Relaxed);
    // SAFETY: the engine's static terminated stage.
    let stage = unsafe { CStr::from_ptr(stage) }.to_string_lossy();
    host.log(
        super::RotorFSServerLogError,
        &format!("rdma_failure stage={stage} errno={error} request_id={request} lane={lane}"),
    );
    host.report(false);
}
unsafe extern "C" fn operation_read_profile(native: *mut c_void, length: u64, entries: u32) {
    // SAFETY: the connection's live projection.
    let (_, host, _) = unsafe { projected(native) };
    READS.record(length, entries);
    host.report(false);
}
unsafe extern "C" fn operation_injected_status(native: *mut c_void, operation: u32) -> c_int {
    // SAFETY: the connection's live projection.
    let (_, host, _) = unsafe { projected(native) };
    host.faults.injected_status.map_or(0, |status| {
        // SAFETY: the host's callback and context.
        unsafe { status(host.context, operation) }
    })
}
/// On without a host callback, as for a host that names no App Group.
unsafe extern "C" fn operation_fast_reads(native: *mut c_void) -> bool {
    // SAFETY: the connection's live projection.
    let (_, host, _) = unsafe { projected(native) };
    host.fast_reads.is_none_or(|fast_reads| {
        // SAFETY: the host's callback and context.
        unsafe { fast_reads(host.context) }
    })
}
unsafe extern "C" fn clock() -> f64 {
    seconds()
}
static OPERATIONS: server_operations::Io = server_operations::Io {
    read: operation_read,
    write: operation_write,
    finish: operation_finish,
    wait: operation_wait,
    readable: operation_readable,
    closed: operation_closed,
    stopped: operation_stopped,
    clock,
    read_failure: operation_read_failure,
    read_profile: operation_read_profile,
    injected_status: operation_injected_status,
    fast_reads: operation_fast_reads,
};

struct Start {
    entry: unsafe extern "C" fn(*mut c_void) -> *mut c_void,
    job: *mut c_void,
}
extern "C" fn started(start: *mut c_void) -> *mut c_void {
    // Sessions, read lanes and the control loop serve every request at the
    // listener's class: pthread_create does not inherit QoS.
    // SAFETY: sets only this thread's own class.
    unsafe { libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_USER_INITIATED, 0) };
    // SAFETY: launch transferred exactly one boxed start to this thread.
    let start = unsafe { Box::from_raw(start.cast::<Start>()) };
    // SAFETY: the job launch was handed, run once on its own thread.
    unsafe { (start.entry)(start.job) }
}
/// Starts `entry(job)` on its own thread; the token is the thread itself.
pub(super) unsafe extern "C" fn launch(
    _: *mut c_void,
    entry: unsafe extern "C" fn(*mut c_void) -> *mut c_void,
    job: *mut c_void,
    error: *mut c_int,
) -> *mut c_void {
    let start = Box::into_raw(Box::new(Start { entry, job }));
    let mut thread: libc::pthread_t = 0;
    // SAFETY: an exclusive output and a boxed start the new thread takes.
    let code = unsafe { libc::pthread_create(&mut thread, ptr::null(), started, start.cast()) };
    // SAFETY: the owner's exclusive error output.
    unsafe { *error = code };
    if code != 0 {
        // SAFETY: no thread started, so the start is still ours.
        drop(unsafe { Box::from_raw(start) });
        return ptr::null_mut();
    }
    ptr::without_provenance_mut(thread)
}
pub(super) unsafe extern "C" fn join(_: *mut c_void, thread: *mut c_void) -> c_int {
    // SAFETY: a token launch returned and nobody joined yet.
    unsafe { libc::pthread_join(thread.addr(), ptr::null_mut()) }
}
unsafe extern "C" fn capture(channel: *mut c_void, error: *mut c_int) -> *mut c_void {
    // SAFETY: the registry lock keeps the owner's channel alive for the call.
    let channel = unsafe { &*channel.cast::<ServerChannel>() };
    channel.stop.store(1, SeqCst);
    // SAFETY: the host's live channel; its retain is the capture's own.
    let handle = unsafe { (channel.io.retain)(channel.handle) };
    // SAFETY: the owner's exclusive error output.
    unsafe { *error = if handle.is_null() { libc::EIO } else { 0 } };
    if handle.is_null() {
        return ptr::null_mut();
    }
    Box::into_raw(Box::new(Retained {
        cancel: channel.io.cancel,
        release: channel.io.release,
        handle,
    }))
    .cast()
}
unsafe extern "C" fn cancel(handle: *mut c_void) {
    // SAFETY: a capture's retain, consumed once.
    let retained = unsafe { Box::from_raw(handle.cast::<Retained>()) };
    // SAFETY: the capture's own retain of the host's channel.
    unsafe {
        (retained.cancel)(retained.handle);
        (retained.release)(retained.handle);
    }
}
unsafe extern "C" fn close(channel: *mut c_void) {
    // SAFETY: the owner's channel, which no worker uses any more.
    let channel = unsafe { Box::from_raw(channel.cast::<ServerChannel>()) };
    // SAFETY: the host's channel, whose retain the owner held.
    unsafe {
        (channel.io.cancel)(channel.handle);
        (channel.io.release)(channel.handle);
    }
}
unsafe extern "C" fn channel_read(
    channel: *mut c_void,
    bytes: *mut u8,
    length: usize,
    deadline: f64,
) -> c_int {
    // SAFETY: the owner's live channel.
    unsafe { &*channel.cast::<ServerChannel>() }.read_full(bytes, length, deadline)
}
unsafe extern "C" fn channel_write(
    channel: *mut c_void,
    bytes: *const u8,
    length: usize,
    deadline: f64,
) -> c_int {
    // SAFETY: the owner's live channel.
    unsafe { &*channel.cast::<ServerChannel>() }.write_full(bytes, length, deadline)
}
unsafe extern "C" fn channel_finish(channel: *mut c_void, deadline: f64) -> c_int {
    // SAFETY: the owner's live channel.
    unsafe { &*channel.cast::<ServerChannel>() }.finish(deadline)
}
unsafe extern "C" fn channel_check(channel: *mut c_void) -> c_int {
    // SAFETY: the owner's live channel.
    unsafe { &*channel.cast::<ServerChannel>() }.check()
}
/// The route list for a query on `channel`: the GID of the port on the
/// cable it arrived over (inventory::carries).
unsafe extern "C" fn channel_routes(channel: *mut c_void, list: *mut u8) -> c_int {
    // SAFETY: the owner's live channel.
    let arrival = unsafe { &*channel.cast::<ServerChannel>() }.arrival_interface();
    let arrival = arrival.as_ref().map_or(ptr::null(), |name| name.as_ptr());
    // SAFETY: a terminated name or null, and the owner's route-list record.
    unsafe { crate::inventory::RotorFSCopyRDMARouteList(arrival, list) }
}
unsafe extern "C" fn random(bytes: *mut u8, length: usize) {
    // SAFETY: the caller's exclusive output range.
    unsafe { libc::arc4random_buf(bytes.cast(), length) };
}
unsafe extern "C" fn transport(
    native: *mut c_void,
    channel: *mut c_void,
    lane: u32,
    out: *mut Transport,
) -> c_int {
    let projection = Box::into_raw(Box::new(Projection {
        channel: channel.cast(),
        host: native.cast(),
        lane,
    }));
    // SAFETY: the owner's live channel and its exclusive output record.
    unsafe {
        out.write(Transport {
            native: projection.cast(),
            stop: &(*channel.cast::<ServerChannel>()).stop,
            operations: &OPERATIONS,
        });
    }
    0
}
unsafe extern "C" fn drop_transport(native: *mut c_void) {
    // SAFETY: a projection transport made, dropped once.
    drop(unsafe { Box::from_raw(native.cast::<Projection>()) });
}
#[allow(clippy::too_many_arguments)]
unsafe extern "C" fn session_event(
    native: *mut c_void,
    channel: *mut c_void,
    connected: bool,
    share: *const [u8; 16],
    trust: *const [u8; 16],
    fingerprint: *const [u8; 64],
    writable: bool,
    tcp: bool,
    page: *const crate::telemetry::Page,
) {
    // SAFETY: the server's host and the worker's live channel and records.
    let (host, channel, share, trust, fingerprint) = unsafe {
        (
            &*native.cast::<Host>(),
            &*channel.cast::<ServerChannel>(),
            &*share,
            &*trust,
            &*fingerprint,
        )
    };
    host.events.session(
        if connected {
            "session_connected"
        } else {
            "session_disconnected"
        },
        share,
        trust,
        fingerprint,
        writable,
        transport_name(tcp),
        channel.link_class(),
        page,
    );
    if !connected {
        host.report(true);
    }
}
unsafe extern "C" fn control_result(
    native: *mut c_void,
    wire: *const u8,
    error: *const c_char,
    writable: bool,
    tcp: bool,
    runtime: bool,
) {
    // SAFETY: the server's host, the owner's whole request and its static
    // code or null.
    let (host, wire, error) = unsafe {
        (
            &*native.cast::<Host>(),
            &*wire.cast::<[u8; 188]>(),
            (!error.is_null()).then(|| CStr::from_ptr(error)),
        )
    };
    host.events.write(&control_line(
        wire,
        error,
        writable,
        runtime.then(|| transport_name(tcp)),
    ));
}
unsafe extern "C" fn release(native: *mut c_void) {
    // SAFETY: the server's host, released once after every worker joined.
    let host = unsafe { Box::from_raw(native.cast::<Host>()) };
    host.report(true);
}
/// The production effects.
pub(super) const IO: Io = Io {
    launch,
    join,
    capture,
    cancel,
    close,
    read: channel_read,
    write: channel_write,
    finish: channel_finish,
    check: channel_check,
    clock,
    random,
    routes: channel_routes,
    endpoint: crate::endpoint::create_server,
    transport,
    drop_transport,
    session_event,
    control_result,
    release,
};

/// Reads one 188-byte control record that has begun to arrive, within the
/// control timeout: None at a clean end of the stream, on a stop, a timeout,
/// a short record or a failed read.
fn control_request(descriptor: c_int, stop: &AtomicBool) -> Option<[u8; 188]> {
    let mut wire = [0; 188];
    let mut done = 0;
    // The library's tests write a record in parts from a thread this loop
    // never waits for, so there a record has an hour to arrive whole.
    let timeout = if cfg!(test) {
        3600.
    } else {
        crate::server::TLShareServerControlTimeoutSeconds as f64
    };
    let deadline = seconds() + timeout;
    while done < wire.len() {
        if stop.load(SeqCst) {
            return None;
        }
        let remaining = deadline - seconds();
        if remaining <= 0. {
            return None;
        }
        let mut event = libc::pollfd {
            fd: descriptor,
            events: libc::POLLIN,
            revents: 0,
        };
        // SAFETY: one exclusive poll record.
        let ready = unsafe {
            libc::poll(
                &mut event,
                1,
                milliseconds(remaining, STOP_POLL_MILLISECONDS),
            )
        };
        if ready == 0 || (ready < 0 && errno().0 == libc::EINTR) {
            continue;
        }
        if ready < 0 {
            return None;
        }
        // SAFETY: the record's exclusive unread rest.
        let count = unsafe {
            libc::read(
                descriptor,
                wire[done..].as_mut_ptr().cast(),
                wire.len() - done,
            )
        };
        if count < 0 && matches!(errno().0, libc::EINTR | libc::EAGAIN) {
            continue;
        }
        if count <= 0 {
            return None;
        }
        done += count as usize;
    }
    Some(wire)
}
/// Applies each control record from the host's control descriptor until a
/// stop, the end of the stream, or a record that does not arrive whole.
fn control_loop(server: &Server) {
    let host = host(server);
    let descriptor = host.control.as_raw_fd();
    while !host.control_stop.load(SeqCst) {
        let mut event = libc::pollfd {
            fd: descriptor,
            events: libc::POLLIN,
            revents: 0,
        };
        // SAFETY: one exclusive poll record.
        let ready = unsafe { libc::poll(&mut event, 1, STOP_POLL_MILLISECONDS) };
        if ready == 0 || (ready < 0 && errno().0 == libc::EINTR) {
            continue;
        }
        if ready < 0 || event.revents & (libc::POLLERR | libc::POLLNVAL) != 0 {
            break;
        }
        if event.revents & libc::POLLIN == 0 {
            if event.revents & libc::POLLHUP != 0 {
                break;
            }
            continue;
        }
        let Some(wire) = control_request(descriptor, &host.control_stop) else {
            break;
        };
        server.control(&wire);
    }
}
unsafe extern "C" fn control_main(job: *mut c_void) -> *mut c_void {
    // SAFETY: create handed this thread one boxed lease of the server.
    let server = unsafe { Box::from_raw(job.cast::<Arc<Server>>()) };
    control_loop(&server);
    ptr::null_mut()
}

/// A descriptor of the caller's, duplicated above the standard ones.
fn duplicate(descriptor: c_int) -> Result<OwnedFd, c_int> {
    if descriptor < 0 {
        return Err(libc::EBADF);
    }
    // SAFETY: a descriptor number; fcntl checks it.
    let copy = unsafe { libc::fcntl(descriptor, libc::F_DUPFD_CLOEXEC, libc::STDERR_FILENO + 1) };
    if copy < 0 {
        return Err(nonzero(errno().0));
    }
    // SAFETY: the new descriptor is this call's alone.
    Ok(unsafe { OwnedFd::from_raw_fd(copy) })
}
/// A server for `config` over the effects `io`, with its control loop
/// running and share_ready written.
///
/// # Safety
/// `config` is a complete configuration whose pointers are null or live for
/// the call, as RotorFSServerCreate requires.
pub(super) unsafe fn create(config: &HostConfig, io: Io) -> Result<Arc<Server>, c_int> {
    // SAFETY: the caller's channel table, or null.
    let channel = unsafe { config.channel.as_ref() }
        .and_then(ChannelIo::complete)
        .ok_or(libc::EINVAL)?;
    if config.name.is_null()
        || config.address.is_null()
        || config.port == 0
        || config.peer_count > crate::server::TLShareMaximumAuthorizedPeers as usize
        || (config.peer_count != 0 && config.peers.is_null())
    {
        return Err(libc::EINVAL);
    }
    // SAFETY: the caller's terminated name and address.
    let (name, address) = unsafe {
        (
            CStr::from_ptr(config.name).to_bytes(),
            CStr::from_ptr(config.address).to_bytes(),
        )
    };
    if name.is_empty() || name.len() > protocol::SHARE_NAME_BYTES || address.is_empty() {
        return Err(libc::EINVAL);
    }
    let peers = if config.peer_count == 0 {
        &[][..]
    } else {
        // SAFETY: the caller's peer_count initialized records.
        unsafe { slice::from_raw_parts(config.peers, config.peer_count) }
    };
    // SAFETY: the caller's terminated page path, or null for none.
    let telemetry =
        (!config.telemetry.is_null()).then(|| unsafe { CStr::from_ptr(config.telemetry) });
    let root = duplicate(config.root)?;
    let host = Box::into_raw(Box::new(Host {
        channel,
        context: config.context,
        log: config.log,
        fast_reads: config.fast_reads,
        faults: config.faults,
        events: Events::new(duplicate(config.events)?),
        control: duplicate(config.control)?,
        control_stop: AtomicBool::new(false),
        control_thread: Mutex::new(None),
    }));
    let server = Server::new(
        host.cast(),
        io,
        root,
        config.share,
        name,
        !config.read_only,
        peers,
        telemetry,
    )
    .inspect_err(|_| {
        // SAFETY: a failed construction left the host with us.
        drop(unsafe { Box::from_raw(host) });
    })?;
    let job = Box::into_raw(Box::new(Arc::clone(&server)));
    let mut error = 0;
    // SAFETY: launch takes the boxed lease only when it starts the thread.
    let thread = unsafe { (server.io.launch)(server.native, control_main, job.cast(), &mut error) };
    if thread.is_null() {
        // SAFETY: no thread started, so the lease is still ours.
        drop(unsafe { Box::from_raw(job) });
        return Err(nonzero(error));
    }
    let host = self::host(&server);
    *lock(&host.control_thread) = Some(Thread(thread));
    host.events.write(&ready_line(&config.share));
    Ok(server)
}
/// Stops the control loop, then every session, and drops the caller's
/// server. A failed join keeps the server and its host for another try.
///
/// # Safety
/// The caller's own server from create, which no other call uses meanwhile.
pub(super) unsafe fn destroy(server: *const Server) -> c_int {
    // SAFETY: the caller's live server.
    let owner = unsafe { &*server };
    let host = host(owner);
    host.control_stop.store(true, SeqCst);
    let thread = *lock(&host.control_thread);
    if let Some(thread) = thread {
        if let Err(error) = owner.join_native(thread) {
            return error;
        }
        *lock(&host.control_thread) = None;
    }
    if let Err(error) = owner.stop() {
        return error;
    }
    // SAFETY: every worker joined; the caller's reference is consumed once.
    drop(unsafe { Arc::from_raw(server) });
    0
}
/// Hands the host's channel to the server. Success moves the channel to the
/// server; failure leaves it with the caller.
///
/// # Safety
/// The caller's live server, and a channel its table reaches.
pub(super) unsafe fn accept(server: &Server, channel: *mut c_void) -> c_int {
    let host = host(server);
    let mut text = [0 as c_char; 65];
    // SAFETY: the host's channel and a 65-byte output.
    let error = unsafe { (host.channel.peer_fingerprint)(channel, text.as_mut_ptr()) };
    if error != 0 {
        return error;
    }
    let fingerprint: [u8; 64] = std::array::from_fn(|index| text[index] as u8);
    let owned = Box::into_raw(Box::new(ServerChannel::new(host.channel, channel)));
    match server.accept(Channel(owned.cast()), fingerprint) {
        Ok(()) => 0,
        Err(error) => {
            // SAFETY: the owner refused the channel and kept no alias.
            drop(unsafe { Box::from_raw(owned) });
            error
        }
    }
}

/// Starts a share server for `config`: its control loop reads the control
/// descriptor, and share_ready is on the event descriptor. NULL with
/// `*error` set when the configuration is incomplete or a step fails.
///
/// # Safety
/// `config` is null or a complete RotorFSServerHostConfig whose pointers are
/// null or live for the call; `error` is null or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSServerCreate(
    config: *const HostConfig,
    error: *mut c_int,
) -> *const Server {
    // SAFETY: the caller's configuration or null.
    let created = unsafe { config.as_ref() }
        .ok_or(libc::EINVAL)
        // SAFETY: the caller's complete configuration.
        .and_then(|config| unsafe { create(config, IO) });
    let (server, code) = match created {
        Ok(server) => (Arc::into_raw(server), 0),
        Err(code) => (ptr::null(), code),
    };
    if !error.is_null() {
        // SAFETY: the caller's writable error output.
        unsafe { *error = code };
    }
    server
}
/// # Safety
/// A live server from RotorFSServerCreate and a channel its table reaches,
/// which the caller retains. Only success moves the channel to the server.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSServerAccept(server: *const Server, channel: *mut c_void) -> c_int {
    // SAFETY: the caller's live server and channel.
    unsafe { accept(&*server, channel) }
}
/// # Safety
/// A live server from RotorFSServerCreate; it may run beside admission,
/// control and connection workers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSServerMaintain(server: *const Server) -> c_int {
    // SAFETY: the caller's live server through the call.
    let server = unsafe { &*server };
    let result = server.reap();
    server.expire();
    result.err().unwrap_or(0)
}
/// Whether the server's change journal wants the share's FSEvents stream:
/// from a poll until none came for 600 s. A journal that stops wanting it
/// goes dormant as it answers, so the host may stop the stream.
///
/// # Safety
/// A live server from RotorFSServerCreate, never beside Destroy.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSServerChangesWanted(server: *const Server) -> bool {
    // SAFETY: the caller's live server through the call.
    let server = unsafe { &*server };
    server.changes.wanted(server.clock())
}
/// What the share's FSEvents stream saw, for the server's change journal:
/// no changes and `watching` when a stream starts, a batch in delivery
/// order, and `watching` false when a wanted stream failed to start or the
/// host stopped watching for good.
///
/// # Safety
/// A live server from RotorFSServerCreate, one call at a time and never
/// beside Destroy; `changes` holds `count` events whose paths are
/// terminated and live for the call, or is null when `count` is 0.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSServerNoteChanges(
    server: *const Server,
    changes: *const Change,
    count: usize,
    watching: bool,
) {
    // SAFETY: the caller's live server through the call.
    let server = unsafe { &*server };
    let root = server.root.as_raw_fd();
    if !watching {
        server.changes.stopped();
    } else if count == 0 {
        server.changes.started(root);
    } else {
        let mut events = Vec::with_capacity(count);
        // SAFETY: the caller's `count` events, lent for the call.
        for change in unsafe { slice::from_raw_parts(changes, count) } {
            // SAFETY: the event's terminated path, lent for the call.
            let path = unsafe { CStr::from_ptr(change.path) };
            events.push((path.to_bytes(), change.flags));
        }
        server.changes.note(root, &events, server.clock());
    }
}
/// # Safety
/// The final call on a server from RotorFSServerCreate: no other call may
/// race it. Failure keeps the server for another try.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSServerDestroy(server: *const Server) -> c_int {
    // SAFETY: the caller's server, used by no other call.
    unsafe { destroy(server) }
}

#[cfg(test)]
#[path = "host_tests.rs"]
pub(super) mod tests;
