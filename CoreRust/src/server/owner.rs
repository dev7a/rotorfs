//! Bounded authorization, admission and session owner. Durable trust stays in
//! Swift; only authenticated control messages replace this process snapshot.
use super::platform::{Channel, Io, Thread};
use crate::{filesystem, protocol, server_protocol::Hello};
use std::{
    ffi::{CStr, c_int, c_void},
    os::fd::OwnedFd,
    ptr,
    sync::{
        Arc, Condvar, Mutex, MutexGuard,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};
/// A batch's descriptors with their items, and the device its reads take
/// advice on: the share's, when it is APFS (read_advice.rs).
pub(crate) type BatchDescriptors = (Vec<(OwnedFd, filesystem::Item)>, Option<u64>);
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Reference {
    pub index: usize,
    pub generation: u64,
}
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Role {
    Primary(Reference),
    Lane(Reference, usize),
    Metadata(Reference),
    /// A link hello's connection, admitted on the entry of its trust. It
    /// makes a link and no session, so it is no part of the entry's
    /// session: it takes none of the entry's places, and it is admitted for
    /// as long as the entry is authorized, whatever session the entry runs.
    /// It runs on its admission's thread and keeps the admission's place
    /// until it ends.
    Link(Reference),
}
#[derive(Clone, Copy)]
pub(super) struct Identity {
    pub trust: [u8; 16],
    pub fingerprint: [u8; 64],
}
impl Identity {
    pub(super) fn matches(&self, other: &Self) -> bool {
        self.trust == other.trust && self.fingerprint.eq_ignore_ascii_case(&other.fingerprint)
    }
}
pub(super) struct Session {
    pub filesystem: Option<Arc<filesystem::Session>>,
    pub writable: bool,
    pub resumable: bool,
    pub deadline: f64,
    pub epoch: u64,
    pub identifier: [u8; 16],
    pub secret: [u8; 32],
    pub identity: Identity,
}
impl Default for Session {
    fn default() -> Self {
        Self {
            filesystem: None,
            writable: false,
            resumable: false,
            deadline: 0.,
            epoch: 0,
            identifier: [0; 16],
            secret: [0; 32],
            identity: Identity {
                trust: [0; 16],
                fingerprint: [0; 64],
            },
        }
    }
}
impl Session {
    pub fn invalidate(&mut self) {
        self.resumable = false;
        self.deadline = 0.;
        self.epoch = 0;
        erase(&mut self.identifier);
        erase(&mut self.secret);
        erase(&mut self.identity.trust);
        erase(&mut self.identity.fingerprint);
    }
    pub fn reset(&mut self) {
        self.invalidate();
        self.filesystem = None;
        self.writable = false;
    }
    fn invalidated(&self) -> bool {
        self.filesystem.is_none()
            && !self.resumable
            && self.epoch == 0
            && self.identifier == [0; 16]
            && self.secret == [0; 32]
            && self.identity.trust == [0; 16]
            && self.identity.fingerprint == [0; 64]
    }
}
impl Drop for Session {
    fn drop(&mut self) {
        self.invalidate();
    }
}
pub(super) fn credentials_equal<const N: usize>(left: &[u8; N], right: &[u8; N]) -> bool {
    left.iter()
        .zip(right)
        .fold(0u8, |difference, (a, b)| difference | (a ^ b))
        == 0
}
fn erase(bytes: &mut [u8]) {
    for b in bytes {
        // SAFETY: exclusively borrowed initialized bytes; keep credential erasure observable.
        unsafe { ptr::write_volatile(b, 0) };
    }
}
#[derive(Default)]
pub(super) struct Worker {
    pub thread: Option<Thread>,
    pub running: bool,
    pub joining: bool,
}
pub(super) struct Lane {
    pub channel: Channel,
    pub hello: Hello,
    pub worker: Worker,
    pub stopping: bool,
}
/// The read lanes a session has beside its primary, at most.
const READ_LANE_SLOTS: usize = protocol::TLShareMaximumReadLanes as usize - 1;
/// The lanes a session has beside its primary, at most: its other read
/// lanes, then its write lanes, one for each read lane, the primary
/// included.
pub(super) const LANE_SLOTS: usize = READ_LANE_SLOTS + protocol::TLShareMaximumReadLanes as usize;
/// Where write lane `lane` is among a session's lanes.
pub(super) fn write_lane_slot(lane: usize) -> usize {
    READ_LANE_SLOTS + lane
}
pub(super) struct Entry {
    pub authorized: bool,
    pub identity: Identity,
    pub device: [u8; 64],
    pub generation: u64,
    pub worker: Worker,
    pub active: bool,
    pub connected: bool,
    pub tcp: bool,
    pub has_transport: bool,
    pub channel: Option<Channel>,
    pub hello: Hello,
    pub session: Session,
    pub fence: Option<c_int>,
    /// The session's lanes beside its primary: read lane `n`, from 1, at
    /// `n - 1`, and write lane `n`, from 0, at `write_lane_slot(n)`.
    pub lanes: [Option<Lane>; LANE_SLOTS],
    pub metadata: Option<Lane>,
}
impl Entry {
    pub(super) fn busy(&self) -> bool {
        self.worker.running
            || self.worker.thread.is_some()
            || self.worker.joining
            || self.fence.is_some()
            || self.metadata.is_some()
    }
    pub fn admitted(&self, reference: Reference) -> bool {
        self.generation == reference.generation
            && self.authorized
            && self.active
            && self.hello.trust() == self.identity.trust
    }
}
pub(super) struct Admission {
    generation: u64,
    fingerprint: [u8; 64],
    channel: Option<Channel>,
    worker: Worker,
}
pub(super) struct State {
    pub entries: Vec<Option<Entry>>,
    admissions: Vec<Option<Admission>>,
    next: u64,
    next_admission: u64,
    pub stopping: bool,
}
impl State {
    fn new() -> Self {
        Self {
            entries: (0..crate::server::TLShareServerMaximumSessions as u64)
                .map(|_| None)
                .collect(),
            admissions: (0..crate::server::TLShareServerMaximumAdmissions as u64)
                .map(|_| None)
                .collect(),
            next: 0,
            next_admission: 0,
            stopping: false,
        }
    }

    pub fn resolve(&self, r: Reference) -> Option<&Entry> {
        self.entries
            .get(r.index)?
            .as_ref()
            .filter(|e| e.generation == r.generation)
    }
    pub fn resolve_mut(&mut self, r: Reference) -> Option<&mut Entry> {
        self.entries
            .get_mut(r.index)?
            .as_mut()
            .filter(|e| e.generation == r.generation)
    }
    fn find(&self, id: &Identity) -> Option<usize> {
        self.entries.iter().position(|e| {
            e.as_ref()
                .is_some_and(|e| e.authorized && e.identity.matches(id))
        })
    }
    /// Authorizes `id`, named with `device`. A peer that is already
    /// authorized and whose entry is busy, as it is while its session runs,
    /// keeps the entry as it is, whichever device the add names: it is
    /// admitted already, and its session runs over the links it has, which
    /// may be on more than one device. An idle entry takes a new device with
    /// a new generation, which ends what the old one admitted, a session
    /// waiting to resume included. EBUSY is a peer whose removal has not
    /// finished.
    pub(super) fn authorize(&mut self, id: Identity, device: [u8; 64]) -> Result<Reference, c_int> {
        if let Some(index) = self.find(&id) {
            let entry = self.entries[index].as_mut().unwrap();
            if entry.device != device && !entry.busy() {
                entry.session.reset();
                entry.generation = next(&mut self.next);
                entry.device = device;
            }
            return Ok(Reference {
                index,
                generation: entry.generation,
            });
        }
        for (index, slot) in self.entries.iter_mut().enumerate() {
            if let Some(e) = slot {
                if !e.authorized && e.identity.matches(&id) {
                    if e.busy() || e.session.filesystem.is_some() {
                        return Err(libc::EBUSY);
                    }
                    e.authorized = true;
                    e.generation = next(&mut self.next);
                    e.device = device;
                    return Ok(Reference {
                        index,
                        generation: e.generation,
                    });
                }
            } else {
                let generation = next(&mut self.next);
                *slot = Some(Entry {
                    authorized: true,
                    identity: id,
                    device,
                    generation,
                    worker: Worker::default(),
                    active: false,
                    connected: false,
                    tcp: false,
                    has_transport: false,
                    channel: None,
                    hello: Hello([0; size_of::<protocol::TLShareHelloWire>()]),
                    session: Session::default(),
                    fence: None,
                    lanes: std::array::from_fn(|_| None),
                    metadata: None,
                });
                return Ok(Reference { index, generation });
            }
        }
        Err(libc::ENOSPC)
    }
}
fn next(value: &mut u64) -> u64 {
    *value = value.wrapping_add(1);
    if *value == 0 {
        *value = 1;
    }
    *value
}
/// How long the process's share servers give one control phase, as the
/// bits of its seconds once a test set it (RotorFSSetServerControlPhase); 0
/// keeps TLControlPhaseTimeoutSeconds.
static CONTROL_PHASE: AtomicU64 = AtomicU64::new(0);
/// How long a share server gives one control phase, in seconds: the read of
/// a hello, the write of its config or refusal, an RDMA lane's proof, and
/// each request, reply and lane wait of a session.
pub(super) fn control_phase() -> f64 {
    match CONTROL_PHASE.load(Ordering::Relaxed) {
        0 => crate::server::TLControlPhaseTimeoutSeconds as f64,
        bits => f64::from_bits(bits),
    }
}
/// Makes the process's share servers give each control phase `seconds` in
/// place of TLControlPhaseTimeoutSeconds. No product code calls it: only the
/// service suite sets it, to the guard it gives the steps of its sessions.
#[unsafe(no_mangle)]
pub extern "C" fn RotorFSSetServerControlPhase(seconds: f64) {
    CONTROL_PHASE.store(seconds.to_bits(), Ordering::Relaxed);
}
pub struct Server {
    pub(super) native: *mut c_void,
    pub(super) io: Io,
    pub(super) root: OwnedFd,
    pub(super) share: [u8; 16],
    pub(super) name: Vec<u8>,
    pub(super) writable: bool,
    /// The page its sessions count their reads and writes into, if the
    /// server was given a path and could create it there.
    pub(crate) telemetry: Option<crate::telemetry::Writer>,
    /// The directories where names appeared, and where directories moved or
    /// went away, from the host's FSEvents stream.
    pub(super) changes: super::changes::Changes,
    state: Mutex<State>,
    changed: Condvar,
}
// SAFETY: all mutable registry/session/worker state is under state. Native effects
// permit concurrent calls and retain their objects through a claimed worker/join.
// Destruction is refused until every native worker is joined; root is immutable.
unsafe impl Send for Server {}
// SAFETY: same registry locking and native concurrent-effect contract as Send.
unsafe impl Sync for Server {}
impl Server {
    pub(super) fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap()
    }
    fn lease(&self) -> Arc<Self> {
        let pointer = ptr::from_ref(self);
        // SAFETY: only Arc-allocated servers exist; a caller or worker already
        // retains a strong reference throughout this increment and conversion.
        unsafe {
            Arc::increment_strong_count(pointer);
            Arc::from_raw(pointer)
        }
    }
    pub(super) fn clock(&self) -> f64 {
        // SAFETY: process-lifetime clock, no owner borrow.
        unsafe { (self.io.clock)() }
    }
    fn spawn(&self, kind: JobKind) -> Result<Thread, c_int> {
        let job = Box::into_raw(Box::new(Job {
            server: self.lease(),
            kind,
        }));
        let mut error = 0;
        // SAFETY: native start launches asynchronously exactly once on success;
        // failure retains no job pointer. Job retains this server until return.
        let thread = unsafe { (self.io.launch)(self.native, run_job, job.cast(), &mut error) };
        if thread.is_null() {
            // SAFETY: failed start leaves the unique job with us.
            unsafe { drop(Box::from_raw(job)) };
            Err(nonzero(error))
        } else {
            Ok(Thread(thread))
        }
    }
    pub(super) fn join_native(&self, thread: Thread) -> Result<(), c_int> {
        // SAFETY: caller claimed this exact token under registry lock; native
        // join destroys the token only on success and never frees a live worker.
        code(unsafe { (self.io.join)(self.native, thread.0) })
    }
    fn capture(&self, channel: Channel) -> Result<Option<super::platform::Cancellation>, c_int> {
        let mut error = 0;
        // SAFETY: registry lock keeps channel alive until TLS retain / fd dup is
        // complete. Native cancellation itself is deferred until after unlock.
        let handle = unsafe { (self.io.capture)(channel.0, &mut error) };
        if error != 0 {
            Err(error)
        } else {
            Ok((!handle.is_null()).then_some(super::platform::Cancellation(handle)))
        }
    }
    fn cancel(&self, handle: Option<super::platform::Cancellation>) {
        if let Some(handle) = handle {
            // SAFETY: consumes the independently retained cancellation handle, without registry lock.
            unsafe { (self.io.cancel)(handle.0) };
        }
    }
    fn close(&self, channel: Channel) {
        // SAFETY: control moved out under lock, all users joined or returning from their sole worker.
        unsafe { (self.io.close)(channel.0) }
    }
    fn wait<'a>(
        &self,
        guard: MutexGuard<'a, State>,
        deadline: Option<Instant>,
    ) -> Result<MutexGuard<'a, State>, c_int> {
        if let Some(deadline) = deadline {
            let Some(duration) = deadline.checked_duration_since(Instant::now()) else {
                return Err(libc::ETIMEDOUT);
            };
            let (guard, result) = self.changed.wait_timeout(guard, duration).unwrap();
            if result.timed_out() {
                Err(libc::ETIMEDOUT)
            } else {
                Ok(guard)
            }
        } else {
            Ok(self.changed.wait(guard).unwrap())
        }
    }
    fn join_claimed(&self, r: Reference, thread: Thread) -> Result<(), c_int> {
        let result = self.join_native(thread);
        let mut state = self.lock();
        let e = state.resolve_mut(r).ok_or(libc::ESTALE)?;
        if e.worker.thread == Some(thread) && e.worker.joining {
            if result.is_ok() {
                e.worker.thread = None;
            }
            e.worker.joining = false;
            self.changed.notify_all();
        }
        result
    }
    fn join_reference(&self, r: Reference, deadline: Option<Instant>) -> Result<(), c_int> {
        let thread = loop {
            let mut state = self.lock();
            let e = state.resolve_mut(r).ok_or(libc::ESTALE)?;
            let Some(thread) = e.worker.thread else {
                return e.fence.map_or(Ok(()), Err);
            };
            if !e.worker.running && !e.worker.joining {
                e.worker.joining = true;
                break thread;
            }
            drop(self.wait(state, deadline)?);
        };
        self.join_claimed(r, thread)?;
        self.lock()
            .resolve(r)
            .and_then(|e| e.fence)
            .map_or(Ok(()), Err)
    }
    pub(super) fn reap(&self) -> Result<(), c_int> {
        let mut failure = None;
        for index in 0..crate::server::TLShareServerMaximumSessions as usize {
            let claim = {
                let mut s = self.lock();
                s.entries[index].as_mut().and_then(|e| {
                    if !e.worker.running && !e.worker.joining {
                        e.worker.thread.map(|t| {
                            e.worker.joining = true;
                            (
                                Reference {
                                    index,
                                    generation: e.generation,
                                },
                                t,
                            )
                        })
                    } else {
                        None
                    }
                })
            };
            if let Some((r, t)) = claim {
                let joined = self.join_claimed(r, t);
                if let Err(error) = joined {
                    failure.get_or_insert(error);
                }
                let mut s = self.lock();
                if joined.is_ok() && s.resolve(r).is_some_and(|e| !e.authorized && !e.busy()) {
                    s.entries[index] = None;
                }
            }
        }
        for index in 0..crate::server::TLShareServerMaximumAdmissions as usize {
            let claim = {
                let mut s = self.lock();
                s.admissions[index].as_mut().and_then(|a| {
                    if !a.worker.running && !a.worker.joining {
                        a.worker.thread.map(|t| {
                            a.worker.joining = true;
                            (a.generation, t)
                        })
                    } else {
                        None
                    }
                })
            };
            if let Some((generation, t)) = claim {
                let joined = self.join_native(t);
                if let Err(error) = joined {
                    failure.get_or_insert(error);
                }
                let mut s = self.lock();
                if let Some(a) = s.admissions[index].as_mut().filter(|a| {
                    a.generation == generation && a.worker.thread == Some(t) && a.worker.joining
                }) {
                    a.worker.joining = false;
                    if joined.is_ok() {
                        s.admissions[index] = None;
                    }
                    self.changed.notify_all();
                }
            }
        }
        failure.map_or(Ok(()), Err)
    }
    pub(super) fn expire(&self) {
        let now = self.clock();
        let mut s = self.lock();
        for e in s.entries.iter_mut().flatten() {
            if !e.worker.running
                && e.session.filesystem.is_some()
                && ((e.session.resumable && e.session.deadline > 0. && now >= e.session.deadline)
                    || (!e.connected && !e.session.resumable && e.session.deadline == 0.))
            {
                e.session.reset();
            }
        }
    }
    // Success transfers the channel to a bounded admission slot. Failure leaves
    // it with the accept loop; no partially initialized slot retains an alias.
    pub(super) fn accept(&self, channel: Channel, fingerprint: [u8; 64]) -> Result<(), c_int> {
        let mut s = self.lock();
        if s.stopping {
            return Err(libc::EINTR);
        }
        if !s
            .entries
            .iter()
            .flatten()
            .any(|e| e.authorized && e.identity.fingerprint.eq_ignore_ascii_case(&fingerprint))
        {
            return Err(libc::EACCES);
        }
        let count = s
            .admissions
            .iter()
            .flatten()
            .filter(|a| a.fingerprint == fingerprint)
            .count();
        if count >= crate::server::TLShareServerMaximumAdmissionsPerFingerprint as usize {
            return Err(libc::EBUSY);
        }
        let index = s
            .admissions
            .iter()
            .position(Option::is_none)
            .ok_or(libc::EBUSY)?;
        let generation = next(&mut s.next_admission);
        s.admissions[index] = Some(Admission {
            generation,
            fingerprint,
            channel: Some(channel),
            worker: Worker {
                running: true,
                ..Default::default()
            },
        });
        match self.spawn(JobKind::Admission {
            reference: Reference { index, generation },
            channel,
            fingerprint,
        }) {
            Ok(thread) => {
                s.admissions[index].as_mut().unwrap().worker.thread = Some(thread);
                Ok(())
            }
            Err(error) => {
                s.admissions[index] = None;
                Err(error)
            }
        }
    }
    fn start(&self, channel: Channel, fingerprint: [u8; 64], hello: Hello) -> Result<(), c_int> {
        let _ = self.reap();
        if !hello.valid(&self.share) {
            return Err(libc::EACCES);
        }
        let identity = Identity {
            trust: hello.trust(),
            fingerprint,
        };
        let r = {
            let mut s = self.lock();
            let index = s.find(&identity).ok_or(libc::EACCES)?;
            if s.stopping {
                return Err(libc::EINTR);
            }
            let e = s.entries[index].as_mut().unwrap();
            let r = Reference {
                index,
                generation: e.generation,
            };
            if hello.metadata_only() {
                return self.start_metadata(e, r, channel, hello);
            }
            if hello.write_lane() {
                return self.start_write_lane(e, r, channel, hello);
            }
            if hello.striped() && hello.lane() != 0 {
                return self.start_lane(e, r, channel, hello);
            }
            r
        };
        if hello.linking() {
            // A link hello asks for no session, so it neither waits for the
            // entry's session to end, as a primary does, nor takes its
            // place. Its connection runs here, on the thread of its
            // admission, whose place it keeps until it ends: the
            // admission's limits bound the link hellos a server serves at
            // once, and the peers that hold them.
            super::connection::run(self, Role::Link(r), channel, hello);
            return Ok(());
        }
        self.start_primary(r, identity, channel, hello)
    }
    fn start_primary(
        &self,
        r: Reference,
        identity: Identity,
        channel: Channel,
        hello: Hello,
    ) -> Result<(), c_int> {
        let deadline = Instant::now() + Duration::from_secs(1);
        loop {
            let mut s = self.lock();
            if s.stopping {
                return Err(libc::EINTR);
            }
            let e = s
                .resolve_mut(r)
                .filter(|e| e.authorized && e.identity.matches(&identity))
                .ok_or(libc::EACCES)?;
            if let Some(error) = e.fence {
                return Err(error);
            }
            if e.worker.running || e.worker.joining {
                drop(self.wait(s, Some(deadline))?);
                continue;
            }
            if e.worker.thread.is_some() {
                drop(s);
                self.join_reference(r, Some(deadline))?;
                continue;
            }
            e.channel = Some(channel);
            e.active = true;
            e.connected = false;
            e.hello = hello.clone();
            e.worker.running = true;
            match self.spawn(JobKind::Connection {
                role: Role::Primary(r),
                channel,
                hello,
            }) {
                Ok(thread) => {
                    e.worker.thread = Some(thread);
                    return Ok(());
                }
                Err(error) => {
                    e.channel = None;
                    e.active = false;
                    e.worker.running = false;
                    return Err(error);
                }
            }
        }
    }
    fn start_lane(
        &self,
        e: &mut Entry,
        r: Reference,
        channel: Channel,
        hello: Hello,
    ) -> Result<(), c_int> {
        let index = hello.lane() as usize;
        let count = hello.lanes() as usize;
        if !e.admitted(r)
            || !e.connected
            || !e.worker.running
            || e.session.filesystem.is_none()
            || e.session.epoch != r.generation
            || hello.trust() != e.identity.trust
            || !e.hello.striped()
            || hello.session_flags() != e.hello.session_flags()
            || e.session.writable != hello.writable()
            || e.hello.reserved() != ((count as u32) << 16)
            || index == 0
            || index >= count
            || count > protocol::TLShareMaximumReadLanes as usize
            || !credentials_equal(&hello.identifier(), &e.session.identifier)
            || !credentials_equal(&hello.secret(), &e.session.secret)
        {
            return Err(libc::EACCES);
        }
        for other in std::iter::once(&e.hello).chain(e.lanes.iter().flatten().map(|l| &l.hello)) {
            if hello.client_gid() == other.client_gid() || hello.server_gid() == other.server_gid()
            {
                return Err(libc::EACCES);
            }
        }
        if e.lanes[index - 1].is_some() {
            return Err(libc::EBUSY);
        }
        let thread = self.spawn(JobKind::Connection {
            role: Role::Lane(r, index - 1),
            channel,
            hello: hello.clone(),
        })?;
        e.lanes[index - 1] = Some(Lane {
            channel,
            hello,
            stopping: false,
            worker: Worker {
                thread: Some(thread),
                running: true,
                joining: false,
            },
        });
        Ok(())
    }
    /// Starts write lane `hello.lane()` of the live writable RDMA session of
    /// `e`: the hello carries the session's ID and secret, counts one write
    /// lane for each of the session's read lanes, and is on the link of the
    /// read lane of its number, by both GIDs and the link's ID. A read
    /// lane's hello must be on a link no other lane of its session is on;
    /// a write lane's must be on its read lane's.
    fn start_write_lane(
        &self,
        e: &mut Entry,
        r: Reference,
        channel: Channel,
        hello: Hello,
    ) -> Result<(), c_int> {
        let index = hello.lane() as usize;
        let count = hello.lanes() as usize;
        let readers = if e.hello.striped() {
            e.hello.lanes() as usize
        } else {
            1
        };
        if !e.admitted(r)
            || !e.connected
            || !e.worker.running
            || e.tcp
            || e.session.filesystem.is_none()
            || e.session.epoch != r.generation
            || hello.trust() != e.identity.trust
            || !hello.writable()
            || !e.session.writable
            || count != readers
            || index >= count
            || !credentials_equal(&hello.identifier(), &e.session.identifier)
            || !credentials_equal(&hello.secret(), &e.session.secret)
        {
            return Err(libc::EACCES);
        }
        // The read lane of the write lane's number: the primary, or a lane
        // that joined and still runs.
        let reader = match index.checked_sub(1) {
            None => &e.hello,
            Some(slot) => match e.lanes[slot].as_ref() {
                Some(lane) if !lane.stopping => &lane.hello,
                _ => return Err(libc::EACCES),
            },
        };
        if hello.client_gid() != reader.client_gid()
            || hello.server_gid() != reader.server_gid()
            || hello.link() != reader.link()
        {
            return Err(libc::EACCES);
        }
        let slot = write_lane_slot(index);
        if e.lanes[slot].is_some() {
            return Err(libc::EBUSY);
        }
        let thread = self.spawn(JobKind::Connection {
            role: Role::Lane(r, slot),
            channel,
            hello: hello.clone(),
        })?;
        e.lanes[slot] = Some(Lane {
            channel,
            hello,
            stopping: false,
            worker: Worker {
                thread: Some(thread),
                running: true,
                joining: false,
            },
        });
        Ok(())
    }
    fn metadata_binding(e: &Entry, r: Reference, hello: &Hello) -> bool {
        e.admitted(r)
            && e.connected
            && e.worker.running
            && !e.tcp
            && e.session.filesystem.is_some()
            && e.session.epoch == r.generation
            && e.session.identity.matches(&e.identity)
            && hello.metadata_only()
            && hello.trust() == e.identity.trust
            && hello.flags() as u64
                == (protocol::TLShareFlagMetadataOnly as u64
                    | protocol::TLShareFlagBulkTCP as u64
                    | if e.session.writable {
                        protocol::TLShareFlagReadWrite as u64
                    } else {
                        0
                    })
            && credentials_equal(&hello.identifier(), &e.session.identifier)
            && credentials_equal(&hello.secret(), &e.session.secret)
    }
    fn start_metadata(
        &self,
        e: &mut Entry,
        r: Reference,
        channel: Channel,
        hello: Hello,
    ) -> Result<(), c_int> {
        if !Self::metadata_binding(e, r, &hello) {
            return Err(libc::EACCES);
        }
        if e.metadata.is_some() {
            return Err(libc::EBUSY);
        }
        let thread = self.spawn(JobKind::Connection {
            role: Role::Metadata(r),
            channel,
            hello: hello.clone(),
        })?;
        // The registry lock prevents the new worker observing a partial child.
        e.metadata = Some(Lane {
            channel,
            hello,
            stopping: false,
            worker: Worker {
                thread: Some(thread),
                running: true,
                joining: false,
            },
        });
        Ok(())
    }
    pub(super) fn metadata_authorized(e: &Entry, r: Reference) -> bool {
        e.metadata
            .as_ref()
            .is_some_and(|child| !child.stopping && Self::metadata_binding(e, r, &child.hello))
    }
    pub(super) fn lane_authorized(e: &Entry, r: Reference, index: usize) -> bool {
        let Some(l) = e.lanes.get(index).and_then(Option::as_ref) else {
            return false;
        };
        !l.stopping
            && e.admitted(r)
            && e.connected
            && e.session.filesystem.is_some()
            && e.session.epoch == r.generation
            && l.hello.trust() == e.identity.trust
            // A read lane's hello asks for the session its primary's asked
            // for; a write lane's is its own shape, and always writable.
            && (l.hello.write_lane() || l.hello.session_flags() == e.hello.session_flags())
            && e.session.writable == l.hello.writable()
            && credentials_equal(&l.hello.identifier(), &e.session.identifier)
            && credentials_equal(&l.hello.secret(), &e.session.secret)
    }
    /// The fingerprint of the certificate that the peer of `role`'s session
    /// presents on its TLS sessions, in lower case: the one the links to
    /// that peer are kept under. None once the session's entry is gone.
    pub(super) fn fingerprint(&self, role: Role) -> Option<[u8; 64]> {
        let (Role::Primary(r) | Role::Lane(r, _) | Role::Metadata(r) | Role::Link(r)) = role;
        let mut fingerprint = self.lock().resolve(r)?.identity.fingerprint;
        fingerprint.make_ascii_lowercase();
        Some(fingerprint)
    }
    pub(crate) fn admitted(&self, role: Role) -> bool {
        let s = self.lock();
        if s.stopping {
            return false;
        }
        match role {
            Role::Primary(r) => s.resolve(r).is_some_and(|e| e.admitted(r)),
            Role::Lane(r, i) => s.resolve(r).is_some_and(|e| Self::lane_authorized(e, r, i)),
            Role::Metadata(r) => s
                .resolve(r)
                .is_some_and(|e| Self::metadata_authorized(e, r)),
            // The entry the hello was admitted on is still the one its
            // trust is authorized on: a revocation, and a new device for
            // the peer, end it.
            Role::Link(r) => s.resolve(r).is_some_and(|e| e.authorized),
        }
    }
    fn stop_lanes(&self, r: Reference) -> Result<(), c_int> {
        let cancellations = {
            let mut s = self.lock();
            let Some(e) = s.resolve_mut(r) else {
                return Err(libc::ESTALE);
            };
            e.lanes
                .iter_mut()
                .flatten()
                .chain(e.metadata.iter_mut())
                .map(|l| {
                    l.stopping = true;
                    self.capture(l.channel)
                })
                .collect::<Vec<_>>()
        };
        let mut failure = None;
        for result in cancellations {
            match result {
                Ok(handle) => self.cancel(handle),
                Err(error) => {
                    failure.get_or_insert(error);
                }
            }
        }
        for index in 0..LANE_SLOTS {
            let thread = {
                let s = self.lock();
                s.resolve(r)
                    .and_then(|e| e.lanes[index].as_ref())
                    .and_then(|l| l.worker.thread)
            };
            if let Some(thread) = thread {
                self.join_native(thread)?;
                let lane = {
                    let mut s = self.lock();
                    s.resolve_mut(r).and_then(|e| e.lanes[index].take())
                };
                if let Some(lane) = lane {
                    self.close(lane.channel);
                }
            }
        }
        let thread = {
            let s = self.lock();
            s.resolve(r)
                .and_then(|e| e.metadata.as_ref())
                .and_then(|m| m.worker.thread)
        };
        if let Some(thread) = thread {
            self.join_native(thread)?;
            let child = self.lock().resolve_mut(r).and_then(|e| e.metadata.take());
            if let Some(child) = child {
                self.close(child.channel);
            }
        }
        failure.map_or(Ok(()), Err)
    }
    fn finish_connection(&self, role: Role) {
        match role {
            // A link hello's connection holds nothing of its entry, and its
            // admission closes its channel.
            Role::Link(_) => {}
            Role::Metadata(r) => {
                let cancellation = {
                    let mut s = self.lock();
                    s.resolve_mut(r).and_then(|e| {
                        let child = e.metadata.as_mut()?;
                        let parent_stopping = child.stopping;
                        child.stopping = true;
                        child.worker.running = false;
                        self.changed.notify_all();
                        if parent_stopping {
                            // Parent retirement already owns cancellation and its
                            // resume decision. Do not revoke retained credentials.
                            return None;
                        }
                        // Independent sibling failure denies every role before
                        // cancellation, even if capturing the parent channel fails.
                        e.active = false;
                        // An idle transport loss may precede primary EOF on the
                        // same link. Preserve the existing unstriped resume grant;
                        // malformed/ambiguous operations already disable resume.
                        if !e.session.resumable {
                            e.session.invalidate();
                        }
                        e.channel.map(|ch| self.capture(ch))
                    })
                };
                if let Some(Ok(handle)) = cancellation {
                    self.cancel(handle);
                }
                // The primary owns child joins: never join the parent from this worker.
            }
            Role::Lane(r, index) => {
                {
                    let mut s = self.lock();
                    if let Some(l) = s.resolve_mut(r).and_then(|e| e.lanes[index].as_mut()) {
                        l.worker.running = false;
                    }
                    self.changed.notify_all();
                }
                let handle = {
                    let s = self.lock();
                    s.resolve(r)
                        .filter(|e| e.active)
                        .and_then(|e| e.channel)
                        .map(|ch| self.capture(ch))
                };
                if let Some(Ok(handle)) = handle {
                    self.cancel(handle);
                }
            }
            Role::Primary(r) => {
                if let Err(error) = self.stop_lanes(r) {
                    let mut s = self.lock();
                    if let Some(e) = s.resolve_mut(r) {
                        e.fence = Some(error);
                        e.worker.running = false;
                    }
                    self.changed.notify_all();
                    return; // Retain every unjoined lane/channel and report failure without a wait deadlock.
                }
                let channel = {
                    let mut s = self.lock();
                    s.resolve_mut(r).and_then(|e| {
                        e.active = false;
                        e.channel.take()
                    })
                };
                if let Some(ch) = channel {
                    self.close(ch);
                }
                let mut s = self.lock();
                if let Some(e) = s.resolve_mut(r) {
                    e.worker.running = false;
                }
                self.changed.notify_all();
            }
        }
    }
    fn admission(&self, r: Reference, channel: Channel, fingerprint: [u8; 64]) {
        let mut hello = Hello([0; size_of::<protocol::TLShareHelloWire>()]);
        // SAFETY: admission slot owns the channel; native read fills exactly one bounded hello.
        let read = unsafe {
            (self.io.read)(
                channel.0,
                hello.0.as_mut_ptr(),
                hello.0.len(),
                self.clock() + control_phase(),
            )
        };
        if read == 0 {
            // A link hello's connection runs in `start`, on this thread.
            // Its channel stays in the admission's slot, where a stop finds
            // it to cancel, and the slot closes it below. Any other hello's
            // channel leaves the slot for the connection `start` launches.
            let linking = hello.linking();
            let handoff = if linking {
                Some(channel)
            } else {
                let mut s = self.lock();
                s.admissions
                    .get_mut(r.index)
                    .and_then(Option::as_mut)
                    .filter(|a| a.generation == r.generation)
                    .and_then(|a| a.channel.take())
            };
            if let Some(ch) = handoff {
                let trust = hello.trust();
                if let Err(error) = self.start(ch, fingerprint, hello) {
                    if error == libc::EACCES {
                        super::connection::reject(self, ch, trust);
                    }
                    if !linking {
                        self.close(ch);
                    }
                }
            }
        }
        let close = {
            let mut s = self.lock();
            let channel = s
                .admissions
                .get_mut(r.index)
                .and_then(Option::as_mut)
                .filter(|a| a.generation == r.generation)
                .and_then(|a| {
                    a.worker.running = false;
                    a.channel.take()
                });
            self.changed.notify_all();
            channel
        };
        if let Some(channel) = close {
            self.close(channel);
        }
    }
    pub(super) fn observe(
        &self,
        role: Role,
        connected: bool,
        writable: bool,
        tcp: bool,
        channel: Channel,
    ) {
        let Role::Primary(r) = role else {
            return;
        };
        let identity = {
            let mut s = self.lock();
            let Some(e) = s.resolve_mut(r) else {
                return;
            };
            let admitted = e.authorized && e.active;
            let emit = if connected { admitted } else { e.has_transport };
            e.connected = connected && admitted;
            e.tcp = tcp;
            e.has_transport = connected && admitted;
            self.changed.notify_all();
            if !emit {
                return;
            }
            e.identity
        };
        // SAFETY: worker retains channel until after event formatting completes.
        unsafe {
            (self.io.session_event)(
                self.native,
                channel.0,
                connected,
                &self.share,
                &identity.trust,
                &identity.fingerprint,
                writable,
                tcp,
                self.telemetry
                    .as_ref()
                    .map_or(ptr::null(), crate::telemetry::Writer::pointer),
            )
        };
    }
    pub(super) fn disconnect(
        &self,
        id: &Identity,
        revoke: bool,
        timeout: Duration,
    ) -> Result<(), &'static CStr> {
        let (r, cancellations) = {
            let mut s = self.lock();
            let Some(index) = s.find(id) else {
                return Err(if revoke {
                    c"not_authorized"
                } else {
                    c"not_connected"
                });
            };
            let e = s.entries[index].as_mut().unwrap();
            let r = Reference {
                index,
                generation: e.generation,
            };
            if revoke {
                e.authorized = false;
            } // Deny before cancellation or any unlocked wait.
            e.session.invalidate();
            if !revoke && (!e.worker.running || !e.active) {
                if !e.worker.running {
                    e.session.reset();
                }
                return Err(c"not_connected");
            }
            let mut cancellations = Vec::new();
            if e.active
                && let Some(channel) = e.channel
            {
                cancellations.push(self.capture(channel));
            }
            for child in e.lanes.iter_mut().flatten().chain(e.metadata.iter_mut()) {
                child.stopping = true;
                cancellations.push(self.capture(child.channel));
            }
            if !revoke && !cancellations.is_empty() {
                e.active = false;
            }
            self.changed.notify_all();
            (r, cancellations)
        };
        let mut cancellation_failed = false;
        for cancellation in cancellations {
            match cancellation {
                Ok(handle) => self.cancel(handle),
                Err(_) => cancellation_failed = true,
            }
        }
        if cancellation_failed {
            return Err(c"cancel_failed");
        }
        if let Err(error) = self.join_reference(r, Some(Instant::now() + timeout))
            && error != libc::ESTALE
        {
            return Err(join_error(error));
        }
        let mut s = self.lock();
        let Some(e) = s.resolve_mut(r) else {
            return Ok(());
        };
        if !e.worker.running && !e.session.resumable {
            e.session.reset();
        }
        let reset = e.session.invalidated();
        if revoke && !e.authorized && !e.busy() {
            s.entries[r.index] = None;
        }
        if reset {
            Ok(())
        } else {
            Err(c"session_not_reset")
        }
    }
    pub(super) fn stop(&self) -> Result<(), c_int> {
        let handles = {
            let mut s = self.lock();
            s.stopping = true;
            let mut handles = Vec::new();
            for a in s.admissions.iter().flatten().filter(|a| a.worker.running) {
                if let Some(ch) = a.channel {
                    handles.push(self.capture(ch));
                }
            }
            for e in s.entries.iter_mut().flatten() {
                e.session.invalidate();
                if e.active
                    && let Some(ch) = e.channel
                {
                    handles.push(self.capture(ch));
                }
                for child in e.lanes.iter_mut().flatten().chain(e.metadata.iter_mut()) {
                    child.stopping = true;
                    handles.push(self.capture(child.channel));
                }
            }
            self.changed.notify_all();
            handles
        };
        let mut error = None;
        for handle in handles {
            match handle {
                Ok(h) => self.cancel(h),
                Err(e) => {
                    error.get_or_insert(e);
                }
            }
        }
        // Stop every control before joining any worker. A failed native join
        // keeps its token and the entire owner alive for a later retry.
        loop {
            self.reap()?;
            let s = self.lock();
            let mut pending = false;
            let mut retry = false;
            for a in s.admissions.iter().flatten() {
                pending = true;
                if !a.worker.running && !a.worker.joining {
                    retry = true;
                }
            }
            if !pending {
                break;
            }
            if retry {
                drop(s);
                continue;
            } // Completion raced reap: claim it on the next iteration, not a missed wakeup.
            drop(self.changed.wait(s).unwrap());
        }
        let references = {
            let s = self.lock();
            s.entries
                .iter()
                .enumerate()
                .filter_map(|(index, e)| {
                    e.as_ref()
                        .filter(|e| e.worker.thread.is_some() || e.fence.is_some())
                        .map(|e| Reference {
                            index,
                            generation: e.generation,
                        })
                })
                .collect::<Vec<_>>()
        };
        for r in references {
            self.join_reference(r, None)?;
        }
        error.map_or(Ok(()), Err)
    }
}
fn join_error(error: c_int) -> &'static CStr {
    if error == libc::ETIMEDOUT {
        c"timeout"
    } else if [libc::EINVAL, libc::ESRCH, libc::EDEADLK].contains(&error) {
        c"join_failed"
    } else {
        c"wait_failed"
    }
}
fn nonzero(error: c_int) -> c_int {
    if error == 0 { libc::EIO } else { error }
}
fn code(error: c_int) -> Result<(), c_int> {
    if error == 0 { Ok(()) } else { Err(error) }
}
enum JobKind {
    Admission {
        reference: Reference,
        channel: Channel,
        fingerprint: [u8; 64],
    },
    Connection {
        role: Role,
        channel: Channel,
        hello: Hello,
    },
}
struct Job {
    server: Arc<Server>,
    kind: JobKind,
}
unsafe extern "C" fn run_job(pointer: *mut c_void) -> *mut c_void {
    // SAFETY: successful native launch transfers exactly one boxed job to this callback.
    let job = unsafe { Box::from_raw(pointer.cast::<Job>()) };
    match job.kind {
        JobKind::Admission {
            reference,
            channel,
            fingerprint,
        } => job.server.admission(reference, channel, fingerprint),
        JobKind::Connection {
            role,
            channel,
            hello,
        } => {
            super::connection::run(&job.server, role, channel, hello);
            job.server.finish_connection(role);
        }
    }
    ptr::null_mut()
}
impl Drop for Server {
    fn drop(&mut self) {
        // Only successful explicit stop releases the external strong reference;
        // every pending native worker owns its own Arc. Failed joins retain it.
        // SAFETY: native context is exclusively owned after all workers joined.
        unsafe { (self.io.release)(self.native) };
    }
}
impl Server {
    pub(super) fn snapshot(&self, id: &Identity) -> (bool, bool, bool) {
        let s = self.lock();
        let Some(index) = s.find(id) else {
            return (self.writable, false, false);
        };
        let e = s.entries[index].as_ref().unwrap();
        (
            if e.session.filesystem.is_some() {
                e.session.writable
            } else {
                self.writable
            },
            e.tcp,
            e.has_transport,
        )
    }
    pub(super) fn control(&self, wire: &[u8; 188]) {
        let command = u32::from_be_bytes(wire[8..12].try_into().unwrap()) as u64;
        let id = Identity {
            trust: wire[44..60].try_into().unwrap(),
            fingerprint: wire[60..124].try_into().unwrap(),
        };
        let device: [u8; 64] = wire[124..188].try_into().unwrap();
        let valid = u32::from_be_bytes(wire[0..4].try_into().unwrap()) as u64
            == protocol::TLShareServerControlMagic as u64
            && u32::from_be_bytes(wire[4..8].try_into().unwrap()) as u64
                == protocol::TLShareServerControlVersion as u64
            && (protocol::TLShareServerControlDisconnectPeer as u64
                ..=protocol::TLShareServerControlRemoveTrustedPeer as u64)
                .contains(&command)
            && wire[12..28].iter().any(|b| *b != 0)
            && identity_valid(&id)
            && device_valid(&device);
        let (writable, tcp, runtime) = self.snapshot(&id);
        let error = if !valid {
            Some(c"invalid_request")
        } else if wire[28..44] != self.share {
            Some(c"wrong_share")
        } else if command == protocol::TLShareServerControlAddTrustedPeer as u64 {
            self.lock().authorize(id, device).err().map(|error| {
                if error == libc::EBUSY {
                    c"peer_busy"
                } else {
                    c"registry_full"
                }
            })
        } else {
            self.disconnect(
                &id,
                command == protocol::TLShareServerControlRemoveTrustedPeer as u64,
                Duration::from_secs(crate::server::TLShareServerTerminationTimeoutSeconds as u64),
            )
            .err()
        };
        // SAFETY: native formatter borrows fixed initialized wire and static
        // error text synchronously, with no registry lock held during output.
        unsafe {
            (self.io.control_result)(
                self.native,
                wire.as_ptr(),
                error.map_or(ptr::null(), CStr::as_ptr),
                writable,
                tcp,
                runtime,
            )
        };
    }
}
fn identity_valid(id: &Identity) -> bool {
    id.trust.iter().any(|b| *b != 0) && id.fingerprint.iter().all(u8::is_ascii_hexdigit)
}
fn device_valid(device: &[u8; 64]) -> bool {
    let Some(end) = device.iter().position(|b| *b == 0) else {
        return false;
    };
    device[..end]
        .iter()
        .all(|b| b.is_ascii_alphanumeric() || *b == b'_')
        && device[end..].iter().all(|b| *b == 0)
}
impl Server {
    /// A server over `root` whose registry starts with `peers`, reaching its
    /// effects through `io` with `native`. Success takes `native`, which the
    /// server releases once it is dropped; failure leaves it with the caller.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn new(
        native: *mut c_void,
        io: Io,
        root: OwnedFd,
        share: [u8; 16],
        name: &[u8],
        writable: bool,
        peers: &[super::host::Peer],
        telemetry: Option<&CStr>,
    ) -> Result<Arc<Self>, c_int> {
        if name.len() > protocol::SHARE_NAME_BYTES
            || peers.len() > crate::server::TLShareMaximumAuthorizedPeers as usize
        {
            return Err(libc::EINVAL);
        }
        let mut state = State::new();
        for peer in peers {
            let identity = Identity {
                trust: peer.trust,
                fingerprint: peer.fingerprint,
            };
            if !identity_valid(&identity) || !device_valid(&peer.device) {
                return Err(libc::EINVAL);
            }
            state.authorize(identity, peer.device)?;
        }
        let mut journal = [0; 8];
        // SAFETY: exclusive initialized output, synchronous system RNG.
        unsafe { (io.random)(journal.as_mut_ptr(), journal.len()) };
        Ok(Arc::new(Self {
            native,
            io,
            root,
            share,
            name: name.to_vec(),
            writable,
            // A page that cannot be created leaves the server uncounted.
            telemetry: telemetry.and_then(|path| crate::telemetry::Writer::create(path).ok()),
            changes: super::changes::Changes::new(u64::from_ne_bytes(journal)),
            state: Mutex::new(state),
            changed: Condvar::new(),
        }))
    }
}
impl Server {
    pub(crate) fn serialize<T>(
        &self,
        role: Role,
        operation: impl FnOnce() -> Result<T, c_int>,
    ) -> Result<T, c_int> {
        let state = self.lock();
        if let Role::Metadata(r) = role
            && (state.stopping
                || !state
                    .resolve(r)
                    .is_some_and(|e| Self::metadata_authorized(e, r)))
        {
            return Err(libc::EACCES);
        }
        operation()
    }
    /// The share's change journal after `cursor` in the journal `journal`,
    /// on the server's clock (share opcode 16).
    pub(crate) fn poll_changes(&self, journal: u64, cursor: u64) -> Result<super::Poll, c_int> {
        self.changes.poll(journal, cursor, self.clock())
    }
    /// The session of `role` is not to be resumed: an operation on it
    /// failed after some of it may have taken effect, or was malformed. A
    /// lane says so too: a write lane's session is resumable when it has
    /// one read lane, and a write that failed on the lane must not be sent
    /// again. A session with more read lanes than one is never resumable.
    ///
    /// A lane or the metadata sibling can say so after the primary left
    /// and its resume grace began (`connection::disconnected`), since each
    /// runs on a thread of its own. Nothing resumes the session then, and
    /// no expiry would find it (`expire`): it ends here, as `disconnected`
    /// ends a session that is not resumable.
    pub(crate) fn no_resume(&self, role: Role) {
        let r = match role {
            Role::Primary(r) | Role::Metadata(r) | Role::Lane(r, _) => r,
            Role::Link(_) => return,
        };
        if let Some(e) = self.lock().resolve_mut(r) {
            e.session.resumable = false;
            if e.session.deadline > 0. {
                e.session.reset();
            }
        }
    }
    pub(crate) fn lane_descriptor(
        &self,
        role: Role,
        handle: u64,
        writing: bool,
    ) -> Result<(OwnedFd, filesystem::Item), c_int> {
        let Role::Lane(r, index) = role else {
            return Err(libc::EINVAL);
        };
        let s = self.lock();
        let e = s
            .resolve(r)
            .filter(|e| Self::lane_authorized(e, r, index))
            .ok_or(libc::EACCES)?;
        let fs = e.session.filesystem.as_ref().ok_or(libc::EACCES)?;
        let descriptor = fs.duplicate(handle, writing)?;
        let item = fs.handle_stat(handle)?;
        Ok((descriptor, item))
    }
    pub(crate) fn read_batch_admitted(&self, role: Role) -> bool {
        let state = self.lock();
        let reference = match role {
            Role::Primary(reference) | Role::Lane(reference, _) => reference,
            Role::Metadata(_) | Role::Link(_) => return false,
        };
        !state.stopping
            && state.resolve(reference).is_some_and(|entry| {
                entry.connected
                    && entry.session.epoch == reference.generation
                    && match role {
                        Role::Primary(_) => entry.admitted(reference),
                        Role::Lane(_, index) => Self::lane_authorized(entry, reference, index),
                        Role::Metadata(_) | Role::Link(_) => false,
                    }
            })
    }
    /// A batch's descriptors and their items, and the device to advise its
    /// reads on.
    pub(crate) fn read_batch_descriptors(
        &self,
        role: Role,
        handles: &[u64],
    ) -> Result<BatchDescriptors, c_int> {
        let (filesystem, descriptors) = {
            let state = self.lock();
            if state.stopping {
                return Err(libc::EACCES);
            }
            let reference = match role {
                Role::Primary(reference) | Role::Lane(reference, _) => reference,
                Role::Metadata(_) | Role::Link(_) => return Err(libc::EACCES),
            };
            let entry = state
                .resolve(reference)
                .filter(|entry| {
                    entry.connected
                        && entry.session.epoch == reference.generation
                        && match role {
                            Role::Primary(_) => entry.admitted(reference),
                            Role::Lane(_, index) => Self::lane_authorized(entry, reference, index),
                            Role::Metadata(_) | Role::Link(_) => false,
                        }
                })
                .ok_or(libc::EACCES)?;
            let filesystem = entry.session.filesystem.as_ref().ok_or(libc::EACCES)?;
            let descriptors = filesystem.read_descriptors(handles)?;
            (Arc::clone(filesystem), descriptors)
        };
        // All handles belong to the same admitted epoch. Owned snapshots stay
        // valid across close/reopen; stat/pread never hold the registry lock.
        let descriptors = descriptors
            .into_iter()
            .map(|descriptor| {
                let item = filesystem.read_descriptor_item(&descriptor)?;
                Ok((descriptor, item))
            })
            .collect::<Result<_, c_int>>()?;
        Ok((descriptors, filesystem.advised_device()))
    }
    pub(crate) fn lane_commit(
        &self,
        role: Role,
        handle: u64,
    ) -> Result<(filesystem::Item, u64), c_int> {
        let Role::Lane(r, index) = role else {
            return Err(libc::EINVAL);
        };
        let s = self.lock();
        let e = s
            .resolve(r)
            .filter(|e| Self::lane_authorized(e, r, index))
            .ok_or(libc::EACCES)?;
        if !e.session.writable {
            return Err(libc::EACCES);
        }
        let fs = e.session.filesystem.as_ref().ok_or(libc::EACCES)?;
        fs.commit_stat(handle)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn identity(value: u64) -> Identity {
        let mut trust = [0; 16];
        trust[..8].copy_from_slice(&value.to_ne_bytes());
        Identity {
            trust,
            fingerprint: [b'a'; 64],
        }
    }
    fn device(value: &[u8]) -> [u8; 64] {
        let mut device = [0; 64];
        device[..value.len()].copy_from_slice(value);
        device
    }
    #[test]
    fn authorization_is_bounded_and_stale_generations_never_resolve() {
        let mut s = State::new();
        let first = s.authorize(identity(1), [0; 64]).unwrap();
        for value in 2..=crate::server::TLShareServerMaximumSessions {
            s.authorize(identity(value as u64), [0; 64]).unwrap();
        }
        assert_eq!(s.authorize(identity(999), [0; 64]), Err(libc::ENOSPC));
        assert!(
            s.resolve(Reference {
                index: usize::MAX,
                generation: first.generation
            })
            .is_none()
        );
        let e = s.resolve_mut(first).unwrap();
        e.authorized = false;
        let replacement = s.authorize(identity(1), [0; 64]).unwrap();
        assert_eq!(replacement.index, first.index);
        assert_ne!(replacement.generation, first.generation);
        assert!(s.resolve(first).is_none());
        let mut case = identity(1);
        case.fingerprint.fill(b'A');
        assert_eq!(s.authorize(case, [0; 64]), Ok(replacement));
        s.next = u64::MAX;
        let updated = s.authorize(case, device(b"rdma_en9")).unwrap();
        assert_ne!(updated.generation, 0);
        assert!(s.resolve(replacement).is_none());
    }
    /// A peer on two cables is named with whichever device its newest route
    /// is on. An add that names another device than the one its entry holds
    /// leaves a busy entry exactly as it is, whichever of its worker's states
    /// or its fence makes it busy, and the entry takes the device once it is
    /// idle.
    #[test]
    fn an_add_naming_another_device_leaves_a_busy_peer_alone() {
        let mut s = State::new();
        let r = s.authorize(identity(1), device(b"rdma_en4")).unwrap();
        let busy: [fn(&mut Entry, bool); 4] = [
            |e, on| e.worker.running = on,
            |e, on| e.worker.thread = on.then(|| Thread(ptr::dangling_mut())),
            |e, on| e.worker.joining = on,
            |e, on| e.fence = on.then_some(libc::EDEADLK),
        ];
        for set in busy {
            set(s.resolve_mut(r).unwrap(), true);
            s.resolve_mut(r).unwrap().session.resumable = true;
            assert_eq!(s.authorize(identity(1), device(b"rdma_en5")), Ok(r));
            let e = s.resolve(r).unwrap();
            assert!(e.authorized && e.session.resumable);
            assert_eq!(e.device, device(b"rdma_en4"));
            set(s.resolve_mut(r).unwrap(), false);
        }
        let moved = s.authorize(identity(1), device(b"rdma_en5")).unwrap();
        assert_eq!(moved.index, r.index);
        assert_ne!(moved.generation, r.generation);
        assert!(s.resolve(r).is_none());
        let e = s.resolve(moved).unwrap();
        assert!(!e.session.resumable);
        assert_eq!(e.device, device(b"rdma_en5"));
    }
    #[test]
    fn failed_join_and_retained_lanes_prevent_slot_reuse() {
        let mut s = State::new();
        let r = s.authorize(identity(1), [0; 64]).unwrap();
        let token = Thread(ptr::dangling_mut());
        s.resolve_mut(r).unwrap().worker.thread = Some(token);
        s.resolve_mut(r).unwrap().authorized = false;
        assert_eq!(s.authorize(identity(1), [0; 64]), Err(libc::EBUSY));
        let e = s.resolve_mut(r).unwrap();
        e.worker.thread = None;
        e.fence = Some(libc::EDEADLK);
        assert_eq!(s.authorize(identity(1), [0; 64]), Err(libc::EBUSY));
        let e = s.resolve_mut(r).unwrap();
        e.fence = None;
        e.worker.joining = true;
        assert_eq!(s.authorize(identity(1), [0; 64]), Err(libc::EBUSY));
        s.resolve_mut(r).unwrap().worker.joining = false;
        assert!(s.authorize(identity(1), [0; 64]).is_ok());
        assert!(s.resolve(r).is_none());
    }
    #[test]
    fn resume_invalidation_erases_every_binding_and_is_idempotent() {
        let mut session = Session {
            resumable: true,
            deadline: 55.,
            epoch: 88,
            identifier: [1; 16],
            secret: [2; 32],
            identity: identity(1),
            filesystem: None,
            writable: false,
        };
        session.invalidate();
        assert!(session.invalidated());
        session.invalidate();
        assert!(session.invalidated());
        assert_eq!(session.deadline, 0.);
    }
    #[test]
    fn local_control_identity_and_device_fields_reject_hidden_suffixes() {
        assert!(identity_valid(&identity(1)));
        assert!(!identity_valid(&identity(0)));
        let mut bad = identity(1);
        bad.fingerprint[63] = b'g';
        assert!(!identity_valid(&bad));
        assert!(device_valid(&device(b"rdma_en9")));
        assert!(device_valid(&[0; 64]));
        assert!(!device_valid(&[b'a'; 64]));
        let mut bad = device(b"rdma_en9");
        bad[63] = 1;
        assert!(!device_valid(&bad));
        assert!(!device_valid(&device(b"rdma-en9")));
        assert!(!device_valid(&device("rdmá".as_bytes())));
    }
}

#[cfg(test)]
#[path = "owner_tests.rs"]
mod lifecycle_tests;
