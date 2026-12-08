//! Whole client write admission, partial commit policy and parallel accounting.
//! No ledger or mutable state borrow spans native I/O, joining or teardown.
use super::*;
use crate::{buffers, lanes, protocol::WriteExtent};
use std::{cell::UnsafeCell, ffi::CStr};
#[derive(Default)]
pub struct State {
    parallel: bool,
}
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Core {
    reader: *mut Reader,
    session: *const Session,
    metadata: *mut super::metadata::State,
    state: *mut State,
}
struct Facts {
    count: u32,
    index: u32,
    writable: bool,
    tcp: bool,
    /// The reader is a write lane: its number 0 is no primary's.
    write_lane: bool,
}
/// A write's outcome as RotorFSReaderWrite returns it: the flags say which
/// outputs the server's response set, and the attributes are a complete
/// TLShareResponseWire as the server answered it; the failure's code is 0 on
/// success.
#[repr(C)]
pub struct Outcome {
    success: bool,
    has_charge: bool,
    has_written: bool,
    has_attributes: bool,
    charge: u64,
    written: usize,
    attributes: [u8; size_of::<protocol::TLShareResponseWire>()],
    failure: super::NativeFailure,
}
const _: () = {
    use std::mem::offset_of;
    assert!(size_of::<Outcome>() == 168 && align_of::<Outcome>() == 8);
    assert!(offset_of!(Outcome, success) == 0 && offset_of!(Outcome, has_charge) == 1);
    assert!(offset_of!(Outcome, has_written) == 2 && offset_of!(Outcome, has_attributes) == 3);
    assert!(offset_of!(Outcome, charge) == 8 && offset_of!(Outcome, written) == 16);
    assert!(offset_of!(Outcome, attributes) == 24 && offset_of!(Outcome, failure) == 152);
};

struct Runtime<'a> {
    core: Core,
    buffers: *const buffers::Buffers,
    length: u64,
    buffer_error: c_int,
    handle: u64,
    /// The file ranges the buffers' bytes fill, in order.
    extents: &'a [WriteExtent],
    charged: u64,
    wants_attributes: bool,
}
#[derive(Default)]
pub(crate) struct ResultValue {
    pub(crate) success: bool,
    pub(crate) charge: Option<u64>,
    pub(crate) written: Option<usize>,
    pub(crate) attributes: Option<Response>,
    pub(crate) error: Option<Failure>,
}
impl Runtime<'_> {
    fn facts(&self) -> Facts {
        // SAFETY: each lane operation owns its reader monitor through completion.
        let state = unsafe { &*(*self.core.reader).metadata.get() };
        Facts {
            count: state.lanes,
            index: state.lane,
            writable: state.writable.load(Ordering::Relaxed),
            tcp: state.tcp,
            // SAFETY: the same retained reader; its identity never changes.
            write_lane: unsafe { (*self.core.reader).write_lane() },
        }
    }
    fn error(&self, message: Option<&'static CStr>, code: c_int) -> Option<Failure> {
        Some(Failure { code, message })
    }
    fn session(&self) -> &Session {
        // SAFETY: the retained reader owns its session.
        unsafe { &*self.core.session }
    }
    /// Whether the family can take a write; the caller holds this lane's
    /// monitor. A family that cannot fails as `fail` fails it.
    fn ensure(&self, result: &mut ResultValue) -> bool {
        match self.session().check_locked(protocol::TLShareOperationWrite) {
            Ok(()) => true,
            Err(failure) => {
                self.fail();
                result.error = Some(failure);
                false
            }
        }
    }
    /// Ends the reads on this write's lanes (read_operations::drain), timed
    /// for the write profile.
    ///
    /// # Safety
    /// As for `read_operations::drain`: the caller holds the monitor.
    unsafe fn drain(&self) {
        let started = std::time::Instant::now();
        // SAFETY: the caller's monitor, as for the drain itself.
        unsafe { super::read_operations::drain(self.core.reader) };
        crate::write_profile::record_drain(crate::read_profile::elapsed_ns(started));
    }
    /// Fails this lane's session terminally; the caller holds its monitor.
    ///
    /// A write lane publishes its failure and retires nothing, as a read
    /// lane's batch does: its part of a split write holds its own monitor
    /// and not the primary's, so its cleanup could run beside the
    /// primary's, which cancels each lane's control. The primary ends the
    /// family when it accounts the write (`gather`), and learns there
    /// whether this lane lost its transport.
    fn fail(&self) {
        // SAFETY: the retained reader, whose identity never changes.
        let reader = unsafe { &*self.core.reader };
        if reader.write_lane() {
            // SAFETY: the lane's monitor excludes its control's replacement.
            let lost = unsafe { reader.transport_failed() };
            self.session().defer_failure(!lost);
        } else {
            self.session().terminal_locked();
        }
    }
    fn attributes(
        &self,
        wire: &[u8; size_of::<protocol::TLShareResponseWire>()],
    ) -> Option<Response> {
        self.wants_attributes.then_some(Response(*wire))
    }
    /// The checks every write passes before any of it is sent, under the
    /// lane's monitor: the session and the handle, the buffers and the
    /// ranges, and the family's lanes. The lane's facts and whether it is
    /// the primary inside a parallel write of its own; None for an empty
    /// write, which sends nothing; the refusal otherwise, in `out`.
    fn admit(&self, out: &mut ResultValue) -> Result<Option<(Facts, bool)>, ()> {
        // SAFETY: retained owner, foreground monitor, copied projections only.
        let (facts, known, failed, parallel) = unsafe {
            (
                self.facts(),
                reader_get_handle(self.core.reader, self.handle),
                crate::session::RotorFSSessionFailed(self.core.session),
                (*self.core.state).parallel,
            )
        };
        if !facts.writable || failed || !known.has_size {
            out.error = self.error(
                Some(if facts.writable {
                    c"unknown remote write handle"
                } else {
                    c"share is read-only"
                }),
                if facts.writable {
                    libc::EBADF
                } else {
                    libc::EROFS
                },
            );
            return Err(());
        }
        if self.buffer_error != 0 {
            out.error = self.error(Some(c"invalid write buffers"), self.buffer_error);
            return Err(());
        }
        if self.length == 0 {
            return Ok(None);
        }
        if self.length > protocol::TLShareMaximumWriteBytes as u64
            || !protocol::write_extents_valid(self.extents, self.length)
        {
            out.error = self.error(Some(c"invalid remote write range"), libc::EINVAL);
            return Err(());
        }
        if !self.ensure(out) {
            return Err(());
        }
        Ok(Some((facts, parallel)))
    }
    /// A write on the lane's own channel, whose monitor the caller holds: a
    /// session's write when it has no write lane, which ends the reads on
    /// its lanes first, and a lane's part of a parallel write.
    fn write(&self, out: &mut ResultValue) -> bool {
        let (facts, parallel) = match self.admit(out) {
            Ok(Some(admitted)) => admitted,
            Ok(None) => return true,
            Err(()) => return false,
        };
        if facts.tcp && self.extents.len() > 1 {
            return self.each(out);
        }
        if facts.count > 1
            && facts.index == 0
            && !facts.write_lane
            && !parallel
            && self.length > protocol::TLSharePayloadBytes as u64
        {
            return self.parallel(facts, out);
        }
        let response = if facts.tcp {
            // SAFETY: the primary monitor owns the synchronous TCP cache. A
            // write through any handle may alias its file, so invalidate all.
            unsafe { self.drain() };
            // SAFETY: buffer layout retains all immutable source allocations
            // through this synchronous transaction and all control callbacks.
            unsafe {
                crate::client::write_segments(
                    &(*self.core.reader).client(),
                    (*self.core.reader).accounting.next(),
                    self.handle,
                    self.extents[0].offset,
                    (&*self.buffers).segments(),
                    self.length as usize,
                )
            }
        } else {
            // A write lane reads nothing, so it has nothing to end.
            if !parallel && !facts.write_lane {
                // SAFETY: operation monitor; all previous stream work joins before rebind.
                unsafe { self.drain() };
                if !self.ensure(out) {
                    return false;
                }
            }
            // SAFETY: own drain above, or primary's family drain before parallel submission.
            unsafe { (*self.core.metadata).active.store(0, Ordering::Relaxed) };
            // SAFETY: the monitor this write holds; the drain joined the
            // lane's stream worker, and a write lane has none.
            unsafe { self.carry(self.core.reader) }
        };
        self.account(&facts, parallel, response, out)
    }
    /// Sends the write's cells through `lane`'s port and takes the server's
    /// answer: this lane's own port, or the port of the write lane that
    /// carries a primary's write.
    ///
    /// # Safety
    /// The caller holds `lane`'s monitor, and no read holds a slot of its
    /// pool.
    unsafe fn carry(&self, lane: *mut Reader) -> crate::client::ClientResult {
        // The drain returned every bank's slots to the lane's pool, and no
        // read left a cell with the lane: the write's cells take theirs
        // from a full pool. A write lane's pool holds nothing between its
        // writes.
        // SAFETY: the lane's monitor, which the caller holds.
        debug_assert!(unsafe { super::read_operations::drained(lane) });
        // SAFETY: immutable layout and backing leases outlive this write.
        let sources = unsafe { (&*self.buffers).segments() };
        // SAFETY: the lane's monitor, which the caller holds.
        match unsafe { super::read_operations::pool(lane) } {
            // A lane without a slab has no slot for a cell.
            None => crate::client::ClientResult {
                error: libc::EINVAL,
                ..crate::client::result()
            },
            // SAFETY: immutable sources outlive all synchronous transfer callbacks; registered
            // storage remains retained through terminal cleanup if DMA is outstanding.
            Some(pool) => unsafe {
                let reader = &*lane;
                // The lane's port, held through the write with the
                // context whose slab is the port's.
                let port = reader.port();
                let verbs = reader.verbs(port.as_deref());
                let doorbell = || reader.accounting.next();
                let live = crate::cells::port_io::liveness(&verbs);
                let lent =
                    super::read_operations::lend(port.as_deref(), &verbs, &pool, &doorbell, &live);
                match lent {
                    // A lane without a port, or without a control to
                    // ring its doorbell on, writes nothing.
                    None => crate::client::ClientResult {
                        error: libc::EINVAL,
                        ..crate::client::result()
                    },
                    Some(transport) => crate::cells::port_write::write(
                        &transport,
                        reader.accounting.next(),
                        self.handle,
                        self.extents,
                        sources,
                        self.length as usize,
                    ),
                }
            },
        }
    }
    /// Accounts the server's answer to a write this reader sent whole, in
    /// its own ledger, and fails the session for an answer that leaves the
    /// commit unknown. The caller holds this reader's monitor.
    fn account(
        &self,
        facts: &Facts,
        parallel: bool,
        response: crate::client::ClientResult,
        out: &mut ResultValue,
    ) -> bool {
        if response.has_partial {
            // SAFETY: validated complete response; ledger serialized by this lane's monitor.
            let partial = unsafe {
                reader_partial_write(
                    self.core.reader,
                    self.handle,
                    self.extents,
                    response.response.as_ptr(),
                    self.charged,
                    parallel,
                )
            };
            out.charge = Some(partial.charge);
            out.written = Some(partial.prefix as usize);
            if partial.attributes {
                out.attributes = self.attributes(&response.response);
            }
        }
        if response.error != 0 {
            if response.terminal {
                self.fail();
            }
            let message = if !facts.tcp && response.refused_before_data {
                Some(c"share refused the write before receiving it")
            } else if response.terminal {
                Some(c"share write commit state is ambiguous; the session is closed")
            } else {
                None
            };
            out.error = self.error(message, response.error);
            return false;
        }
        let wire = Response(response.response);
        // SAFETY: verified final commit, serialized ledger; no reference spans callbacks.
        self.session().record_generation(wire.u64(32));
        // SAFETY: the monitor serializes the ledger.
        unsafe { reader_set_size(self.core.reader, self.handle, wire.u64(48)) };
        out.written = Some(self.length as usize);
        out.attributes = self.attributes(&wire.0);
        out.charge = Some(if parallel {
            0
        } else {
            // SAFETY: confirmed write and serialized ledger, complete response bytes.
            unsafe { reader_charge(self.core.reader, self.handle, wire.0.as_ptr(), self.charged) }
        });
        if !parallel {
            // SAFETY: the lane's retained reader counts each whole committed write once.
            unsafe { &*self.core.reader }
                .telemetry
                .add_write(self.length as usize);
        }
        true
    }
    /// A primary's write on its session's write lanes, for a caller that
    /// holds no monitor. The primary's monitor is held for the write's
    /// checks and again for its accounting, and not while the cells
    /// travel: the read lanes, the primary's own among them, read on
    /// meanwhile.
    ///
    /// A write of one payload or less, and every write of a session with
    /// one write lane, travels on write lane 0, under that lane's monitor.
    /// A longer one is split over the write lanes, each part under its own
    /// lane's monitor. A failure that fails the session, another lane's or
    /// the write's own, takes each lane's monitor after the write let it
    /// go. A write whose family ended while its cells travelled, with or
    /// without a resume since, fails with its commit unknown and ends
    /// nothing more.
    fn write_on_lanes(&self, out: &mut ResultValue) -> bool {
        // SAFETY: the caller retains the primary through return.
        let owner = unsafe { &*self.core.reader };
        let (facts, lease, before) = {
            let _held = owner.session.monitor();
            let facts = match self.admit(out) {
                Ok(Some((facts, _))) => facts,
                Ok(None) => return true,
                Err(()) => return false,
            };
            // SAFETY: the monitor owns membership; the snapshot retains
            // every lane through the write.
            let lease = unsafe { owner.family() };
            if lease.writers.is_empty() {
                // The session lost its write lanes since the caller asked.
                return self.write(out);
            }
            if lease.writers.len() != facts.count as usize {
                self.fail();
                out.error = self.error(Some(c"incomplete write lane group"), libc::EIO);
                return false;
            }
            // SAFETY: the ledger is copied before any lane writes.
            let before = unsafe { reader_get_handle(self.core.reader, self.handle) };
            (facts, lease, before)
        };
        let sent = if facts.count > 1 && self.length > protocol::TLSharePayloadBytes as u64 {
            let (family, result) = self.split(facts.count, lease.clone(), true);
            Sent::Split(Box::new(family), result)
        } else {
            let carrier = lease.writers[0].reader;
            // SAFETY: the snapshot retains the write lane, whose monitor
            // serializes its port's operations.
            let lane = unsafe { &*carrier };
            let _carried = lane.session.monitor();
            // A lane the session's end reached before this write sends
            // nothing.
            // SAFETY: the write lane's monitor is held.
            let ended = unsafe {
                crate::session::RotorFSSessionFailed(&*lane.session) || !lane.has_control()
            };
            Sent::One(if ended {
                crate::client::ClientResult {
                    error: libc::EIO,
                    terminal: true,
                    ..crate::client::result()
                }
            } else {
                // SAFETY: the write lane's monitor is held, and its pool is
                // its writes' alone.
                let response = unsafe { self.carry(carrier) };
                if response.error != 0 && response.terminal {
                    // The primary fails the family when it accounts this
                    // answer, and asks each lane whether it lost its
                    // transport: the write lane says so while its monitor
                    // is held, as a split's part does (`fail`).
                    // SAFETY: the write lane's monitor is held.
                    let lost = unsafe { lane.transport_failed() };
                    lane.session.defer_failure(!lost);
                }
                response
            })
        };
        let _held = owner.session.monitor();
        if !owner.is_current(&lease) {
            // The family the write travelled on is gone, and a session that
            // resumed since is another: nothing of it is failed for this.
            if let Sent::Split(family, result) = sent {
                family.forget(result.lanes);
            }
            out.charge = Some(self.charged);
            // SAFETY: the lanes' jobs have joined; the reservation is kept
            // once, with no replay and no prefix.
            unsafe { reader_add_committed(self.core.reader, self.charged) };
            out.error = self.error(
                Some(c"share write commit state is ambiguous; the session is closed"),
                libc::EIO,
            );
            return false;
        }
        match sent {
            Sent::One(response) => self.account(&facts, false, response, out),
            Sent::Split(family, result) => self.gather(*family, result, before, out),
        }
    }
    /// A TCP session's write of several ranges: one TLS Write per range in
    /// order, each accounted as a write of its own, until one fails. Each
    /// range's fallback charge is its share of the write's, the last range
    /// taking what rounding left. A failed write reports what the ranges
    /// before it committed and what its own range reports. The attributes
    /// are those of the last range that committed bytes, or none when it
    /// answered without them, since an earlier range's no longer hold.
    fn each(&self, out: &mut ResultValue) -> bool {
        let (mut start, mut written, mut charge) = (0, 0, 0);
        let mut shared = 0;
        for (index, extent) in self.extents.iter().enumerate() {
            let share = if index + 1 == self.extents.len() {
                self.charged - shared
            } else {
                (self.charged as u128 * extent.length as u128 / self.length as u128) as u64
            };
            shared += share;
            // SAFETY: the caller retains the buffers and their sources
            // through return; the part shares them.
            let part = unsafe { (&*self.buffers).slice(start, extent.length) };
            let range = Runtime {
                core: self.core,
                buffers: &*part,
                length: part.info().length,
                buffer_error: part.info().error,
                handle: self.handle,
                extents: std::slice::from_ref(extent),
                charged: share,
                wants_attributes: self.wants_attributes,
            };
            let mut one = ResultValue::default();
            let success = range.write(&mut one);
            if one.attributes.is_some() || one.written.is_some_and(|n| n > 0) {
                out.attributes = one.attributes;
            }
            if !success {
                // A range whose outcome is unknown reports no prefix of its
                // own, as a write of one range does.
                out.error = one.error;
                out.written = (index > 0 || one.written.is_some())
                    .then(|| written + one.written.unwrap_or(0));
                out.charge =
                    (index > 0 || one.charge.is_some()).then(|| charge + one.charge.unwrap_or(0));
                return false;
            }
            written += one.written.unwrap_or(0);
            charge += one.charge.unwrap_or(0);
            start += extent.length;
        }
        out.written = Some(written);
        out.charge = Some(charge);
        true
    }
    fn uncertain(&self, out: &mut ResultValue) {
        out.charge = Some(self.charged);
        // SAFETY: jobs joined; retain full reservation once, no replay or false prefix.
        unsafe { reader_add_committed(self.core.reader, self.charged) };
        self.fail();
    }
    /// A write of more than one payload by a primary with more than one
    /// lane and no write lane: its read lanes split the data, once their
    /// reads have ended. The caller holds the primary's monitor.
    fn parallel(&self, facts: Facts, out: &mut ResultValue) -> bool {
        // SAFETY: primary monitor; joins all old read workers before starting writes.
        unsafe { self.drain() };
        if !self.ensure(out) {
            return false;
        }
        // SAFETY: the foreground monitor owns membership during this
        // admission; the family lease retains every lane.
        let lease = unsafe { (&*self.core.reader).family() };
        if lease.children.len().checked_add(1) != Some(facts.count as usize) {
            self.fail();
            out.error = self.error(Some(c"incomplete write lane group"), libc::EIO);
            return false;
        }
        // SAFETY: the ledger is copied before jobs.
        let before = unsafe { reader_get_handle(self.core.reader, self.handle) };
        let (family, result) = self.split(facts.count, lease, false);
        self.gather(family, result, before, out)
    }
    /// Splits the write over `count` lanes of `lease` and waits for every
    /// part: the session's write lanes when `writers`, each under its own
    /// monitor, or its read lanes, of which lane 0 is this primary and
    /// writes on the caller's thread under the monitor the caller holds.
    fn split(
        &self,
        count: u32,
        lease: super::Family,
        writers: bool,
    ) -> (Family<'_>, lanes::WriteResult) {
        let group = crate::dispatch::Group::new();
        let family = Family {
            runtime: self,
            lease,
            writers,
            group,
            parts: std::array::from_fn(|_| UnsafeCell::new(None)),
            finals: std::array::from_fn(|_| UnsafeCell::new(None)),
            errors: std::array::from_fn(|_| UnsafeCell::new(None)),
        };
        // SAFETY: the flag changes only on the primary's caller, which holds
        // its monitor when its own read lane writes: the nested primary
        // write then runs synchronously on this thread, and all auxiliary
        // jobs join before the flag is reset. A write on write lanes nests
        // none and leaves the flag alone.
        let result = unsafe {
            if !writers {
                (*self.core.state).parallel = true;
            }
            // The lanes split the data, so each lane writes the ranges its
            // part fills.
            let result = lanes::write(
                |index, start, length| lane_prepare(&family, index, start, length),
                |index, start, length, written| lane_write(&family, index, start, length, written),
                |index, job, context| lane_start(&family, index, job, context),
                || lane_join(&family),
                count,
                0,
                self.length as usize,
            );
            if !writers {
                (*self.core.state).parallel = false;
            }
            result
        };
        (family, result)
    }
    /// Accounts a split write whose parts have all returned, in the
    /// primary's ledger, under the primary's monitor.
    fn gather(
        &self,
        family: Family<'_>,
        result: lanes::WriteResult,
        before: Handle,
        out: &mut ResultValue,
    ) -> bool {
        family.forget(result.lanes);
        let first_error = if result.error == 0 {
            None
        } else {
            family
                .errors
                .get(result.failed_lane as usize)
                // SAFETY: every job joined; each lane wrote only its own slot.
                .and_then(|error| unsafe { (*error.get()).take() })
                .or_else(|| self.error(Some(c"incomplete lane write"), result.error))
        };
        // SAFETY: session supports atomic status read after jobs have joined.
        if first_error.is_some()
            // SAFETY: session supports atomic status read after jobs have joined.
            || unsafe { crate::session::RotorFSSessionFailed(self.core.session) }
        {
            out.error = first_error
                .or_else(|| self.error(Some(c"parallel write state is uncertain"), libc::EIO));
            self.uncertain(out);
            return false;
        }
        // Each lane's final answer carries the attributes its commit stat-ed.
        // SAFETY: every job joined; each lane wrote only its own slot.
        let finals: [Option<Response>; MAX_LANES] =
            std::array::from_fn(|index| unsafe { (*family.finals[index].get()).take() });
        let Some(merged) = lanes::merge_finals(&finals[..result.lanes as usize]) else {
            out.error = self.error(Some(c"parallel write attributes are missing"), libc::EIO);
            self.uncertain(out);
            return false;
        };
        // Jobs joined; the primary monitor serializes generation publication.
        self.session().record_generation(merged.u64(32));
        // SAFETY: the ledger snapshot is restored before charging once.
        out.charge = Some(unsafe {
            reader_reconcile_write(
                self.core.reader,
                self.handle,
                before,
                merged.0.as_ptr(),
                self.charged,
            )
        });
        out.written = Some(self.length as usize);
        out.attributes = self.attributes(&merged.0);
        // SAFETY: the retained primary counts the whole confirmed parallel write once.
        unsafe { &*self.core.reader }
            .telemetry
            .add_write(self.length as usize);
        true
    }
}
/// What a primary's write on its write lanes sent: one lane's answer, or a
/// split's parts.
enum Sent<'a> {
    One(crate::client::ClientResult),
    Split(Box<Family<'a>>, lanes::WriteResult),
}
const MAX_LANES: usize = protocol::TLShareMaximumReadLanes as usize;
struct Family<'a> {
    runtime: &'a Runtime<'a>,
    lease: super::Family,
    /// The lanes that write are the session's write lanes, not its read
    /// lanes.
    writers: bool,
    /// Auxiliary lane jobs on the user-initiated global queue.
    group: crate::dispatch::Group,
    parts: [UnsafeCell<Option<Box<buffers::Buffers>>>; MAX_LANES],
    /// Each lane's final response, written only by that lane's job.
    finals: [UnsafeCell<Option<Response>>; MAX_LANES],
    /// Each lane's failure, written only by that lane's job.
    errors: [UnsafeCell<Option<Failure>>; MAX_LANES],
}
impl Family<'_> {
    /// The reader of the lane that writes part `index`.
    fn lane(&self, index: u32) -> *mut Reader {
        if self.writers {
            self.lease.writers[index as usize].reader
        } else {
            self.lease.reader(index as usize)
        }
    }
    /// Drops the handle from the ledger of each of the first `lanes` lanes
    /// that kept a copy of it for its part: every one but read lane 0,
    /// which is the primary, whose ledger keeps the handle.
    fn forget(&self, lanes: u32) {
        for index in u32::from(!self.writers)..lanes {
            // SAFETY: a validated family index; all jobs joined, so the
            // lane's ledger is this caller's.
            unsafe { reader_forget(self.lane(index), self.runtime.handle) };
        }
    }
}
fn lane_prepare(family: &Family<'_>, index: u32, start: usize, length: usize) {
    // SAFETY: bounded lane engine, serial preparations before any job submission.
    let r = family.runtime;
    // SAFETY: immutable retained contents; only Rust byte ranges are
    // created here. The child shares the backing lease through all parallel jobs.
    let source = unsafe { (&*r.buffers).slice(start as u64, length as u64) };
    // SAFETY: one serial assignment per slot before jobs read it; no borrowed state spans callback.
    unsafe { *family.parts[index as usize].get() = Some(source) };
    // SAFETY: native family owns lane, all ledgers idle until preparations finish.
    unsafe {
        reader_copy_size(r.core.reader, family.lane(index), r.handle);
    }
}
fn lane_write(
    family: &Family<'_>,
    index: u32,
    start: u64,
    length: usize,
    written: &mut usize,
) -> c_int {
    // SAFETY: retained family, jobs may overlap only for distinct lanes.
    let r = family.runtime;
    // SAFETY: serial preparation completed before dispatch; immutable owner
    // remains retained until every lane joins, including during session failure.
    let buffers = unsafe {
        (&*family.parts[index as usize].get())
            .as_deref()
            .expect("prepared part")
    };
    let reader = family.lane(index);
    // SAFETY: the snapshot retains a child, the caller the primary. Read lane
    // zero is the primary, and runs on the caller's thread under its monitor;
    // every other lane's job, and every write lane's, takes its own.
    let _monitor = (family.writers || index != 0).then(|| unsafe { &*reader }.session.monitor());
    let extents = protocol::write_extents_part(r.extents, start, length as u64);
    // SAFETY: complete synchronous write borrows buffers until return; source
    // cannot be released by reentrant cleanup because the family owns it.
    let result = unsafe { execute(reader, buffers, r.handle, &extents, 0, true) };
    // SAFETY: lane engine lends exclusive output; native API cleared it before
    // the prior call and preserved zero when the result reported no prefix.
    *written = result.written.unwrap_or(0);
    if result.success {
        // SAFETY: only this lane's job writes its slot, joined before reading.
        unsafe { *family.finals[index as usize].get() = result.attributes };
    }
    // SAFETY: only this lane's job writes its slot, joined before reading.
    unsafe { *family.errors[index as usize].get() = result.error };
    if result.success { 0 } else { libc::EIO }
}
/// A lane engine job's context, lent until the engine's unconditional join.
struct Lent(*mut c_void);
// SAFETY: the engine lends the context to exactly this one job and joins it
// before the context's stack frame returns.
unsafe impl Send for Lent {}
impl Lent {
    fn get(&self) -> *mut c_void {
        self.0
    }
}
fn lane_start(
    family: &Family<'_>,
    _: u32,
    job: unsafe extern "C" fn(*mut c_void),
    job_context: *mut c_void,
) -> c_int {
    let context = Lent(job_context);
    family
        .group
        .submit(crate::dispatch::USER_INITIATED, move || {
            // SAFETY: the job runs once, asynchronously, and the stack family
            // keeps its context until the engine's join returns.
            unsafe { job(context.get()) }
        });
    0
}
fn lane_join(family: &Family<'_>) {
    // The stack family and group stay until every lent job has returned.
    family.group.wait();
}
/// Writes the buffers' bytes into `extents` of `handle`, which they fill in
/// order.
pub(crate) unsafe fn execute(
    reader: *mut Reader,
    buffers: *const buffers::Buffers,
    handle: u64,
    extents: &[WriteExtent],
    charged: u64,
    wants_attributes: bool,
) -> ResultValue {
    // SAFETY: retained native owner and segments, monitor held through synchronous call and all joins.
    let r = unsafe { runtime(reader, buffers, handle, extents, charged, wants_attributes) };
    let mut result = ResultValue::default();
    result.success = r.write(&mut result);
    result
}
/// The write of the buffers' bytes into `extents` of `handle` by `reader`.
///
/// # Safety
/// The caller retains the native owner, the layout and its segments through
/// the write.
unsafe fn runtime<'a>(
    reader: *mut Reader,
    buffers: *const buffers::Buffers,
    handle: u64,
    extents: &'a [WriteExtent],
    charged: u64,
    wants_attributes: bool,
) -> Runtime<'a> {
    // SAFETY: the caller's retained owner.
    let owner = unsafe { &*reader };
    // SAFETY: retained reader owns every operation record for its full lifetime.
    let storage = unsafe { (&*reader).storage() };
    let core = Core {
        reader,
        session: storage.session,
        metadata: storage.metadata,
        state: owner.write.get(),
    };
    // SAFETY: the caller retains this immutable layout and its segments through return.
    let info = unsafe { (&*buffers).info() };
    Runtime {
        core,
        buffers,
        length: info.length,
        buffer_error: info.error,
        handle,
        extents,
        charged,
        wants_attributes,
    }
}
/// Writes the buffers' bytes into `extents` of `handle`, as `execute` does,
/// for a caller that holds no monitor of the reader's and whose reads of the
/// file have retired: the volume's flush.
///
/// A session with write lanes first lets the file's read-ahead go, and only
/// that file's (`read_operations::retire_handle`): the write travels on the
/// write lanes (`Runtime::write_on_lanes`), which holds the primary's
/// monitor only for its checks and its accounting, so the read lanes read
/// on beside it and keep what they hold of every other file. A session
/// with none takes the primary's monitor for the whole write and ends every
/// read on its lanes (`read_operations::drain`). A read-ahead that cannot
/// be let go fails the write before anything of it is sent.
///
/// # Safety
/// As for `execute`, without the monitor, which this takes.
pub(crate) unsafe fn write(
    reader: *mut Reader,
    buffers: *const buffers::Buffers,
    handle: u64,
    extents: &[WriteExtent],
    charged: u64,
    wants_attributes: bool,
) -> ResultValue {
    // SAFETY: the caller retains the owner through return.
    let owner = unsafe { &*reader };
    if owner.writer_count() == 0 {
        let _held = owner.session.monitor();
        // SAFETY: the monitor is held until every write and join finishes.
        return unsafe { execute(reader, buffers, handle, extents, charged, wants_attributes) };
    }
    let started = std::time::Instant::now();
    // SAFETY: the caller's reads of the file have retired.
    let retired = unsafe { super::read_operations::retire_handle(reader, handle) };
    crate::write_profile::record_drain(crate::read_profile::elapsed_ns(started));
    if let Err(failure) = retired {
        return ResultValue {
            error: Some(failure),
            ..ResultValue::default()
        };
    }
    // SAFETY: as for `execute`; the write takes its monitors itself.
    let r = unsafe { runtime(reader, buffers, handle, extents, charged, wants_attributes) };
    let mut result = ResultValue::default();
    result.success = r.write_on_lanes(&mut result);
    result
}
/// Writes the concatenation of `count` segments into the `ranges` file
/// ranges `extents` of `handle`, which it fills in order, under the reader's
/// monitor, which the caller does not hold, and hands back the write's
/// attributes as the server answered them. A layout no write can carry is
/// refused before the write, as the volume's flush refuses one: lengths that
/// overflow, or a nonempty segment without bytes, fail with EINVAL, as do
/// ranges that do not hold the segments' bytes exactly. The monitor is held
/// through every lane job's join: lane zero writes on the caller's thread,
/// and each other lane's job, on the user-initiated global queue, takes that
/// lane's own monitor, as every write lane's does. A session with write
/// lanes lets the file's read-ahead go first, as `write` says. Only the
/// reader session tests call it, through their own declaration; the
/// volume's flush writes through the core directly.
///
/// # Safety
/// The caller retains the native owner, `count` readable segment records
/// whose bytes stay unchanged, and `ranges` readable range records, through
/// return.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn RotorFSReaderWrite(
    reader: *mut Reader,
    segments: *const crate::client::Segment,
    count: usize,
    handle: u64,
    extents: *const WriteExtent,
    ranges: usize,
    charged: u64,
    wants_attributes: bool,
) -> Outcome {
    let records = if count == 0 {
        &[][..]
    } else {
        // SAFETY: the caller lends `count` readable records.
        unsafe { std::slice::from_raw_parts(segments, count) }
    };
    let extents = if ranges == 0 {
        &[][..]
    } else {
        // SAFETY: the caller lends `ranges` readable records.
        unsafe { std::slice::from_raw_parts(extents, ranges) }
    };
    let layout = records
        .iter()
        .map(|segment| crate::client::Segment {
            bytes: segment.bytes,
            length: segment.length,
        })
        .collect();
    let mut outcome = Outcome {
        success: false,
        has_charge: false,
        has_written: false,
        has_attributes: false,
        charge: 0,
        written: 0,
        attributes: [0; size_of::<protocol::TLShareResponseWire>()],
        failure: super::NativeFailure::NONE,
    };
    // SAFETY: the caller retains every segment's bytes through return.
    let buffers = match unsafe { buffers::Buffers::borrowed(layout) } {
        Ok(buffers) => buffers,
        Err(code) => {
            outcome.failure = Failure::server(code).into();
            return outcome;
        }
    };
    // SAFETY: the caller retains the owner through return, and runs no read
    // of the file beside its write.
    let result = unsafe { write(reader, &buffers, handle, extents, charged, wants_attributes) };
    outcome.success = result.success;
    outcome.has_charge = result.charge.is_some();
    outcome.has_written = result.written.is_some();
    outcome.charge = result.charge.unwrap_or(0);
    outcome.written = result.written.unwrap_or(0);
    if let Some(wire) = result.attributes {
        outcome.has_attributes = true;
        outcome.attributes = wire.0;
    }
    outcome.failure = result
        .error
        .map_or(super::NativeFailure::NONE, super::NativeFailure::from);
    outcome
}
