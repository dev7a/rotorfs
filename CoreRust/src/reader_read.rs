//! Read admission, fixed transport selection, lane binding, cache consumption
//! and worker range ownership. A read's errors are plain values; the lane's
//! queue pair is posted and polled directly (verbs.rs).
use super::*;
use crate::{
    cache::{self, Cache, CopyView},
    lanes,
    worker::{self, Worker},
};
use std::{
    cell::Cell,
    ffi::CStr,
    sync::{MutexGuard, atomic::Ordering},
};
#[derive(Clone, Copy)]
struct Core {
    reader: *mut Reader,
    session: *const Session,
    metadata: *mut super::metadata::State,
    worker: *mut Worker,
    cache: *mut Cache,
    copy: *mut CopyView,
}
struct Facts {
    count: u32,
    index: u32,
    tcp: bool,
    control: bool,
    qp: bool,
    /// The stream executor serves this session, so a drain joins it.
    stream: bool,
}
/// A read's outcome: whether it succeeded, and why not.
pub(crate) struct Outcome {
    pub(crate) success: bool,
    pub(crate) error: Option<Failure>,
}
/// A read's outcome as native code reads it (RotorFSReaderReadResult).
#[repr(C)]
pub struct NativeOutcome {
    success: bool,
    failure: super::NativeFailure,
}

core_layout! {
    RotorFSReaderReadResult(NativeOutcome): size 24, align 8 {
        success: 0,
        failure: 8,
    }
}

fn outcome(success: bool, error: Option<Failure>) -> Outcome {
    Outcome { success, error }
}
struct Runtime {
    core: Core,
    transport: crate::verbs::Context,
    policy: Cell<super::policy::Policy>,
    prefetched_read: Cell<u64>,
}
/// Direct CQ ownership of this lane; speculation pauses until drop.
struct Exclusive(*const Worker);
impl Exclusive {
    fn new(runtime: &Runtime) -> Self {
        // SAFETY: the retained reader owns its worker beyond this lane operation.
        unsafe { worker::exclusive_begin(runtime.core.worker) };
        Self(runtime.core.worker)
    }
}
impl Drop for Exclusive {
    fn drop(&mut self) {
        // SAFETY: balances new() while the same lane operation retains the worker.
        unsafe { worker::exclusive_end(self.0) };
    }
}
impl Runtime {
    unsafe fn new(reader: *mut Reader) -> Self {
        // SAFETY: retained reader owns the stable context.
        let owner = unsafe { &*reader };
        // SAFETY: retained opaque owner; storage views have the reader's lifetime.
        let storage = unsafe { (&*reader).storage() };
        // SAFETY: the transport and fixed control are stable through this
        // admitted operation.
        let transport = unsafe { owner.verbs() };
        Self {
            core: Core {
                reader,
                session: storage.session,
                metadata: storage.metadata,
                worker: storage.worker,
                // SAFETY: worker is owned by the retained reader.
                cache: unsafe { worker::cache(storage.worker) },
                copy: storage.copy,
            },
            transport,
            policy: Cell::new(super::policy::Policy::default()),
            prefetched_read: Cell::new(0),
        }
    }
    fn worker(&self) -> &Worker {
        // SAFETY: the retained reader owns its worker through every entrypoint.
        unsafe { &*self.core.worker }
    }
    /// The lane's worker condition, which protects its cache.
    fn condition(&self) -> MutexGuard<'_, ()> {
        self.worker().condition().lock()
    }
    fn file_size(&self) -> u64 {
        // SAFETY: reader owns this allocation through every call; native UI
        // observations use the same atomic word. Only the operation owner writes.
        unsafe { (*self.core.metadata).file_size.load(Ordering::Relaxed) }
    }
    fn facts(&self) -> Facts {
        // SAFETY: the foreground monitor protects the configuration and the
        // transport native publishes; copy before I/O.
        unsafe {
            let reader = &*self.core.reader;
            let state = &*reader.metadata.get();
            Facts {
                count: state.lanes,
                index: state.lane,
                tcp: state.tcp,
                control: (&*reader.control.get()).is_some(),
                qp: reader.has_transport(),
                stream: reader.worker().attached(),
            }
        }
    }
    fn error(&self, message: Option<&'static CStr>, code: c_int) -> Option<Failure> {
        Some(Failure { code, message })
    }
    /// The failure the lane's stream published, else `message` and `code`.
    fn stream_error(&self, message: &'static CStr, code: c_int) -> Option<Failure> {
        let (message, code) = self.worker().failure().unwrap_or((message, code));
        self.error(Some(message), code)
    }
    fn session(&self) -> &Session {
        // SAFETY: the retained reader owns its session.
        unsafe { &*self.core.session }
    }
    /// Whether the family can serve `operation`; the caller holds this lane's
    /// monitor.
    fn ensure(&self, operation: u64, error: &mut Option<Failure>) -> bool {
        match self.session().ensure_locked(operation as u32) {
            Ok(()) => true,
            Err(failure) => {
                *error = Some(failure);
                false
            }
        }
    }
    /// Fails this lane's session terminally; the caller holds its monitor.
    fn fail(&self) {
        self.session().terminal_locked();
    }
    fn reserve(&self, banks: *mut u32, count: u32) -> bool {
        let _lock = self.condition();
        // SAFETY: worker/cache live; condition owns reservation and output range.
        unsafe {
            !(*worker::stop_flag(self.core.worker)).load(Ordering::Acquire)
                && cache::reserve_banks(self.core.cache, banks, count)
        }
    }
    fn release_banks(&self, banks: *const u32, count: u32) {
        let _lock = self.condition();
        // SAFETY: condition serializes cache; input list lives through release.
        unsafe { cache::release_banks(self.core.cache, banks, count) };
        self.worker().condition().notify();
    }
    fn prepare(&self, offset: u64, length: usize, error: &mut Option<Failure>) -> bool {
        // SAFETY: foreground monitor serializes pinned view; worker acquires its
        // condition internally and retains no mutable borrow while waiting.
        let code = unsafe {
            worker::prepare(
                self.core.worker,
                self.file_size(),
                offset,
                length,
                self.core.copy,
            )
        };
        if code != 0 {
            *error = self.stream_error(c"remote read cache unavailable", code);
        }
        code == 0
    }
    // The asynchronous coordinator owns terminal family retirement. Existing
    // serial entrypoints may tear down immediately while their owner is held.
    fn cached(
        &self,
        offset: u64,
        buffer: *mut u8,
        length: usize,
        terminal: bool,
        error: &mut Option<Failure>,
    ) -> bool {
        let facts = self.facts();
        if !facts.control
            || !facts.qp
            || buffer.is_null()
            || offset > self.file_size()
            || length as u64 > self.file_size() - offset
        {
            *error = self.error(Some(c"invalid or disconnected remote read"), libc::EINVAL);
            return false;
        }
        // SAFETY: caller holds operation monitor; native borrows stable slab
        // storage until this read finishes. No payload allocation or conversion.
        let transport = &self.transport;
        let mut completed = 0;
        while completed < length {
            let current = offset + completed as u64;
            let remaining = length - completed;
            if !self.prepare(current, remaining, error) {
                if terminal {
                    self.fail();
                }
                return false;
            }
            // SAFETY: caller monitor serializes foreground pin publication;
            // copying this independent view does not borrow mutable cache state.
            let view = unsafe { *self.core.copy };
            let available = view
                .offset
                .checked_add(view.length as u64)
                .and_then(|end| end.checked_sub(current));
            let count = available.map_or(0, |n| remaining.min(n as usize));
            if current < view.offset || count == 0
                // SAFETY: bounded destination subrange and pinned bank; native
                // copy can overlap fills of OTHER banks, never this pin.
                || !unsafe {
                    cache::copy_bytes(
                        &view, transport.slab, transport.data, transport.slot,
                        current, buffer.add(completed), count,
                    )
                }
            {
                *error = self.error(Some(c"invalid cached RDMA payload"), libc::EPROTO);
                if terminal {
                    self.fail();
                }
                return false;
            }
            completed += count;
            let _lock = self.condition();
            // SAFETY: short value mutation ends before worker submit callback;
            // no mutable Rust borrow spans that callback or eventual job.
            unsafe {
                self.prefetched_read.set(
                    self.prefetched_read.get() + cache::consumed(self.core.cache, current, count),
                );
                cache::read_progress(self.core.cache, offset + completed as u64);
                worker::begin_locked(
                    self.core.worker,
                    self.file_size(),
                    0,
                    0,
                    cache::RotorFSCachePrefetch as u32,
                );
            }
        }
        true
    }
    fn striped(
        &self,
        handle: u64,
        offset: u64,
        buffer: *mut u8,
        length: usize,
        size: u64,
        error: &mut Option<Failure>,
    ) -> bool {
        let facts = self.facts();
        // SAFETY: foreground monitor owns membership during this admission.
        let children = unsafe { (&*self.core.reader).child_count() };
        if facts.index != 0
            || children.checked_add(1) != Some(facts.count as usize)
            || size > i64::MAX as u64
        {
            *error = self.error(Some(c"incomplete striped read session"), libc::EPROTO);
            return false;
        }
        if length == 0 {
            return true;
        }
        // SAFETY: the family lease retains the primary and every child reader.
        let lease = unsafe { (&*self.core.reader).family() };
        let family = Family {
            runtime: self,
            lease,
            handle,
            error: Cell::new(None),
            prefetched: Cell::new(0),
        };
        // SAFETY: synchronous serial callbacks; family/owner/buffer live through
        // return. Each selected lane is retained by family even through failure.
        let code = unsafe {
            lanes::read(
                |index, size, offset, demand| lane_prepare(&family, index, size, offset, demand),
                |index, offset, buffer, length| lane_read(&family, index, offset, buffer, length),
                facts.count,
                size,
                offset,
                buffer,
                length,
            )
        };
        if code != 0 {
            *error = family
                .error
                .take()
                .or_else(|| self.error(Some(c"striped read failed"), code));
        }
        self.prefetched_read.set(family.prefetched.get());
        code == 0
    }
    fn tcp(
        &self,
        handle: u64,
        offset: u64,
        buffer: *mut u8,
        length: usize,
        size: u64,
        error: &mut Option<Failure>,
    ) -> bool {
        // SAFETY: the primary operation monitor excludes fills, metadata and
        // teardown. Own the allocation locally so no cache borrow spans native
        // I/O or reentrant failure cleanup; the reader's slot is empty meanwhile.
        let owner = unsafe { &*self.core.reader };
        // SAFETY: same monitor, with no outstanding TCP cache borrower.
        let mut cache = unsafe { std::mem::take(&mut *owner.tcp_cache.get()) };
        // SAFETY: read() validated this exclusive caller-owned destination.
        if let Some(consumed) = unsafe { cache.copy(handle, offset, buffer, length) } {
            self.prefetched_read.set(consumed);
            crate::read_profile::record_cache_hit();
            // SAFETY: no callback or wire operation occurred; monitor still held.
            unsafe { *owner.tcp_cache.get() = cache };
            return true;
        }
        crate::read_profile::record_cache_miss();
        let mut refill = super::tcp_read::Cache::refill_length(
            offset,
            length,
            size.min(i64::MAX as u64),
            self.policy.get().ahead,
        );
        if refill > length && !cache.admit_refill(length) {
            refill = length;
        }
        let destination = if refill > length {
            match cache.prepare(refill) {
                Ok(bytes) => bytes,
                Err(code) if code == libc::ENOMEM => {
                    owner.read_history.lock().unwrap().forget(handle);
                    refill = length;
                    buffer
                }
                Err(code) => {
                    owner.read_history.lock().unwrap().forget(handle);
                    *error = self.error(Some(c"TCP read-ahead allocation failed"), code);
                    return false;
                }
            }
        } else {
            buffer
        };
        // A large demand bypasses the cache and preserves the existing wire bound.
        let wanted = refill.max(length);
        crate::read_profile::record_range(refill > length, wanted as u64);
        // SAFETY: the destination is either the caller's full writable demand
        // or this local allocation. The retained control has exactly one owner
        // through its response and all CRC-checked payload frames.
        let result = unsafe {
            crate::client::read_tcp(
                &owner.client(),
                owner.accounting.next(),
                handle,
                offset,
                destination,
                wanted,
                length,
            )
        };
        if result.error != 0 {
            // The unverified range never returns to the reader, even on refusal.
            drop(cache);
            owner.read_history.lock().unwrap().forget(handle);
            if result.terminal {
                self.fail();
            }
            *error = self.error(
                if result.terminal {
                    Some(c"the fixed authenticated TCP transport ended; the connection will stop")
                } else {
                    None
                },
                result.error,
            );
            return false;
        }
        // SAFETY: a synchronous platform callback may have cancelled this session;
        // successful wire I/O must not republish cache state after that retirement.
        if unsafe { crate::session::RotorFSSessionFailed(self.core.session) } {
            owner.read_history.lock().unwrap().forget(handle);
            *error = self.error(Some(c"share session is not available"), libc::EIO);
            return false;
        }
        if refill > length {
            cache.publish(
                handle,
                offset,
                length,
                Response(result.response).transferred() as usize,
            );
            // SAFETY: complete validation published the admitted bytes; the
            // demanded prefix fits and its independent FSKit buffer is writable.
            let copied = unsafe { cache.copy(handle, offset, buffer, length) };
            if copied != Some(0) {
                drop(cache);
                self.fail();
                *error = self.error(Some(c"invalid cached TCP payload"), libc::EPROTO);
                return false;
            }
        }
        // SAFETY: primary monitor still held; no native borrow of the allocation
        // survives the TCP transaction. Generation is recorded only after success.
        unsafe { *owner.tcp_cache.get() = cache };
        self.session()
            .record_generation(Response(result.response).u64(32));
        true
    }
    fn read(
        &self,
        handle: u64,
        offset: u64,
        buffer: *mut u8,
        length: usize,
        error: &mut Option<Failure>,
    ) -> bool {
        let facts = self.facts();
        // SAFETY: operation monitor serializes copied handle lookup.
        let known = unsafe { reader_get_handle(self.core.reader, handle) };
        // SAFETY: retained session supports atomic status read.
        let failed = unsafe { crate::session::RotorFSSessionFailed(self.core.session) };
        if !known.has_size
            || failed
            || buffer.is_null()
            || offset > known.size
            || length as u64 > known.size - offset
        {
            *error = self.error(Some(c"unknown remote handle"), libc::EBADF);
            return false;
        }
        if !self.ensure(protocol::TLShareOperationRead as u64, error) {
            return false;
        }
        // SAFETY: retained primary; short history mutex never spans I/O. TCP
        // uses the same dense-run policy, with its own bounded synchronous range.
        self.policy
            .set(unsafe { demand_policy(self.core.reader, handle, offset, length) });
        let success = if facts.tcp {
            self.tcp(handle, offset, buffer, length, known.size, error)
        } else if facts.count > 1 {
            let success = self.striped(handle, offset, buffer, length, known.size, error);
            if !success {
                self.fail();
            }
            success
        } else {
            // SAFETY: foreground owns selection; admitted streams retain their
            // own handle, and ready banks keep their original file identity.
            unsafe {
                worker::select(
                    self.core.worker,
                    handle,
                    known.size,
                    offset,
                    self.policy.get().ahead,
                );
                (*self.core.metadata)
                    .active
                    .store(handle, Ordering::Relaxed);
                (*self.core.metadata)
                    .file_size
                    .store(known.size, Ordering::Relaxed)
            };
            self.cached(offset, buffer, length, true, error)
        };
        if success {
            // SAFETY: retained primary and immutable run token; bounded mutex.
            unsafe {
                demand_credit(
                    self.core.reader,
                    handle,
                    self.policy.get(),
                    self.prefetched_read.get(),
                )
            };
            // SAFETY: the retained reader counts each successful read once.
            unsafe { &*self.core.reader }.telemetry.add_read(length);
        }
        success
    }
}
struct Family<'a> {
    runtime: &'a Runtime,
    lease: super::Family,
    handle: u64,
    error: Cell<Option<Failure>>,
    prefetched: Cell<u64>,
}
fn lane_prepare(family: &Family<'_>, index: u32, size: u64, offset: u64, demand: usize) -> c_int {
    if demand == 0 {
        return 0;
    }
    // SAFETY: validated lane index is in the retained native family.
    let reader = family.lease.reader(index as usize);
    // SAFETY: family lease retains this lane/core through callback.
    let lane = unsafe { Runtime::new(reader) };
    // SAFETY: foreground owns the lane selection. Producers use captured handles
    // and their published banks retain identity across this transition.
    unsafe {
        worker::select(
            lane.core.worker,
            family.handle,
            size,
            offset,
            family.runtime.policy.get().ahead,
        );
        if (*lane.core.metadata).active.load(Ordering::Relaxed) != family.handle {
            (*lane.core.metadata)
                .active
                .store(family.handle, Ordering::Relaxed);
        }
        (*lane.core.metadata)
            .file_size
            .store(size, Ordering::Relaxed);
    }
    let (code, failure) = {
        let _lock = lane.condition();
        // SAFETY: condition serializes worker priming; worker ends cache
        // borrows before submit, and its published failure is read under it.
        unsafe {
            let code = worker::worker_prime_locked(lane.core.worker, size, offset, demand);
            (code, lane.worker().failure_locked())
        }
    };
    if code != 0 {
        let (message, code) = failure.unwrap_or((c"read lane ended", libc::EIO));
        family.error.set(lane.error(Some(message), code));
        return libc::EIO;
    }
    0
}
fn lane_read(
    family: &Family<'_>,
    index: u32,
    offset: u64,
    buffer: *mut u8,
    length: usize,
) -> c_int {
    // SAFETY: serial callbacks, family remains retained through entire lane operation.
    let reader = family.lease.reader(index as usize);
    // SAFETY: the immutable family owns this lane through the call. The
    // caller holds the primary's monitor; a child lane takes its own.
    let _monitor = (index != 0).then(|| unsafe { &*reader }.session.monitor());
    // SAFETY: retained native child and process-lifetime platform table.
    let lane = unsafe { Runtime::new(reader) };
    let mut error = family.error.take();
    let success = lane.cached(offset, buffer, length, true, &mut error);
    family
        .prefetched
        .set(family.prefetched.get() + lane.prefetched_read.get());
    family.error.set(error);
    if success { 0 } else { libc::EIO }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReaderReadHandle(
    reader: *mut Reader,
    handle: u64,
    offset: u64,
    buffer: *mut u8,
    length: usize,
) -> NativeOutcome {
    // SAFETY: the caller retains the owner through return.
    let outcome = unsafe { read_handle(reader, handle, offset, buffer, length) };
    NativeOutcome {
        success: outcome.success,
        failure: outcome
            .error
            .map_or(super::NativeFailure::NONE, super::NativeFailure::from),
    }
}
/// Reads `length` bytes of `handle` at `offset` into `buffer`, through the
/// reader's monitor, which the caller does not hold.
///
/// # Safety
/// The caller retains the reader through return and lends `buffer`.
pub(crate) unsafe fn read_handle(
    reader: *mut Reader,
    handle: u64,
    offset: u64,
    buffer: *mut u8,
    length: usize,
) -> Outcome {
    // SAFETY: the caller retains the owner through return.
    let _held = unsafe { &*reader }.session.monitor();
    // SAFETY: the monitor is held.
    let r = unsafe { Runtime::new(reader) };
    let mut error = None;
    outcome(r.read(handle, offset, buffer, length, &mut error), error)
}

/// Defers watch-triggered retirement while foreground jobs borrow lanes. Watches
/// continue observing EOF; only response ownership or an observed failure suspends.
pub(crate) struct DemandFamily {
    pub(crate) family: super::Family,
    leases: [u64; protocol::TLShareMaximumReadLanes as usize],
}
impl DemandFamily {
    pub(crate) fn failed(&self) -> bool {
        (0..=self.family.children.len()).any(|index| {
            // SAFETY: immutable family retains each session; only atomic flags
            // are observed, without borrowing mutable reader configuration.
            unsafe { crate::session::RotorFSSessionFailed((&*self.family.reader(index)).session()) }
        })
    }
    /// Volume condition elected the final failed cohort: admission is closed
    /// and every actual foreground borrower has returned. Callback-held Arcs
    /// may remain, including older successful cohorts; invalidate their watch
    /// tokens before cleanup so they cannot affect a subsequently rebound owner.
    pub(crate) unsafe fn retire_failed(&self) {
        // SAFETY: family and volume retain primary through this entire call.
        let primary = unsafe { &*self.family.reader(0) };
        let _primary = primary.session.monitor();
        let children: Vec<_> = self
            .family
            .children
            .iter()
            .map(|child| {
                // SAFETY: retained children; primary→child order also waits any
                // reader operation before touching its watch/control resources.
                unsafe { (&*child.reader).session().monitor() }
            })
            .collect();
        for index in 0..=self.family.children.len() {
            // SAFETY: all foreground borrowers returned, monitors held, and
            // closed failed admission prevents any replacement demand lease.
            unsafe { (&*self.family.reader(index)).watch().retire_demands() };
        }
        // No demand lease remains, and the primary's monitor admits no new
        // one. Cleanup takes each child's monitor itself to invalidate it, so
        // the children are released first. It cancels then takes the metadata
        // monitor before retiring its control, so an independent metadata
        // transaction also finishes first.
        drop(children);
        primary.session().terminal_locked();
    }
}
impl Drop for DemandFamily {
    fn drop(&mut self) {
        // SAFETY: final Arc release occurs outside the volume condition and all
        // lane operation guards. Retain primary→child lock order through release
        // so no new family or watch can race the final retirement decision.
        let primary = unsafe { &*self.family.reader(0) };
        let _primary = primary.session.monitor();
        let children: Vec<_> = self
            .family
            .children
            .iter()
            .map(|child| {
                // SAFETY: immutable family retains every child through this scope.
                unsafe { (&*child.reader).session().monitor() }
            })
            .collect();
        let mut final_lease = true;
        for index in 0..=self.family.children.len() {
            // SAFETY: family owns child leases and the volume executor retains
            // primary through guard destruction. Demand jobs have all returned;
            // the stream condition balances watches even after explicit stop.
            final_lease &= unsafe {
                (&*self.family.reader(index))
                    .watch()
                    .release_demand(self.leases[index])
            } == Some(true);
        }
        // The decision is made: the primary's monitor admits no new lease.
        // Cleanup takes each child's monitor itself, so they go first.
        drop(children);
        if final_lease && self.failed() {
            // Every foreground borrower has returned.
            primary.session().terminal_locked();
        }
    }
}

/// Snapshot configuration only while no admitted foreground demand is using
/// the family. Membership is protected by the primary monitor; the returned
/// immutable lease keeps native children alive across their lane operations.
pub(crate) unsafe fn demand_family(
    reader: *mut Reader,
) -> Result<Option<Arc<DemandFamily>>, Failure> {
    // SAFETY: volume retains the primary and excludes its own metadata work.
    let owner = unsafe { &*reader };
    let _monitor = owner.session.monitor();
    // SAFETY: native configuration and membership are protected by the monitor.
    let r = unsafe { Runtime::new(reader) };
    let facts = r.facts();
    if facts.tcp {
        return Ok(None);
    }
    // SAFETY: primary monitor owns membership; retain it before taking child
    // monitors so no watch can clean up a child during configuration validation.
    let family = unsafe { owner.family() };
    let children: Vec<_> = family
        .children
        .iter()
        .map(|child| {
            // SAFETY: immutable family retains child through all monitor guards.
            unsafe { (&*child.reader).session().monitor() }
        })
        .collect();
    if let Err(failure) = owner.session.check_locked(protocol::TLShareOperationRead) {
        // Cleanup takes each lane's monitor to invalidate it; the primary's
        // hold admits no other operation in between.
        drop(children);
        owner.session.terminal_locked();
        return Err(failure);
    }
    if facts.index != 0
        || facts.count == 0
        || facts.count as u64 > protocol::TLShareMaximumReadLanes as u64
        || facts.count as usize != family.children.len() + 1
    {
        return Err(Failure::new(c"incomplete demand read family", libc::EPROTO));
    }
    let mut leases = [0; protocol::TLShareMaximumReadLanes as usize];
    for (index, lease) in leases
        .iter_mut()
        .enumerate()
        .take(family.children.len() + 1)
    {
        // SAFETY: all family monitors held; already-delivered watch events have
        // returned. Future events observe the retirement lease under the condition.
        *lease = unsafe { (&*family.reader(index)).watch().acquire_demand() };
    }
    drop(children);
    #[allow(clippy::arc_with_non_send_sync)]
    Ok(Some(Arc::new(DemandFamily { family, leases })))
}

/// A volume-owned job is the only foreground borrower of this lane. The caller
/// retains its family and disjoint output fragments through return. A failure
/// is returned to the volume coordinator; it must not recursively tear down a
/// family while sibling lane monitors are held.
pub(crate) unsafe fn demand_lane(
    reader: *mut Reader,
    handle: u64,
    size: u64,
    buffer: *mut u8,
    parts: &[(u64, usize, usize)],
    ahead: u64,
) -> (Outcome, u64) {
    // SAFETY: retained lane; no other lane monitor is held by this caller.
    let owner = unsafe { &*reader };
    let _monitor = owner.session.monitor();
    // SAFETY: owner is retained and its monitor excludes control replacement.
    if unsafe { crate::session::RotorFSSessionFailed(&*owner.session) }
        // SAFETY: the same lane monitor owns this control observation.
        || !unsafe { owner.has_control() }
    {
        return (
            outcome(
                false,
                Some(Failure::new(c"share session is not available", libc::EIO)),
            ),
            0,
        );
    }
    // SAFETY: monitor excludes teardown and protects this lane's mutable state.
    let r = unsafe { Runtime::new(reader) };
    // SAFETY: only this foreground lane owner can select its active handle.
    if unsafe { (*r.core.metadata).active.load(Ordering::Relaxed) } != handle {
        // SAFETY: foreground owns the active projection; producer handle and
        // published bank identity are independent from this selection.
        unsafe {
            (*r.core.metadata).active.store(handle, Ordering::Relaxed);
        }
        crate::read_profile::record_handle_switch(0);
    }
    // SAFETY: caller grants sole foreground ownership; short worker condition.
    unsafe { worker::select(r.core.worker, handle, size, parts[0].0, ahead) };
    // SAFETY: lane monitor owns handle selection; worker reads the atomic size.
    unsafe { (*r.core.metadata).file_size.store(size, Ordering::Relaxed) };
    let mut error = None;
    for &(offset, destination, length) in parts {
        // SAFETY: coordinator validates all disjoint output spans before dispatch.
        if !r.cached(
            offset,
            // SAFETY: this request owns the coordinator-validated output span.
            unsafe { buffer.add(destination) },
            length,
            false,
            &mut error,
        ) {
            return (outcome(false, error), r.prefetched_read.get());
        }
    }
    (outcome(true, None), r.prefetched_read.get())
}

pub(crate) struct DemandRead {
    pub(crate) entry: crate::protocol::ReadBatchEntry,
    pub(crate) size: u64,
    pub(crate) buffer: *mut u8,
    pub(crate) ahead: u64,
}

/// The coordinator lends small disjoint request spans to one lane owner.
/// Published cache-only groups can copy while the existing stream owns the CQ.
/// A precheck miss joins that worker before direct batch ownership; coverage a
/// cache-only group loses after its precheck is copied through cached(). Tagged
/// banks survive either way.
/// Every input/output and family lease remains live through this call and the
/// coordinator's subsequent collective retirement, including error paths.
/// `successor()` hands over the lane's next FIFO prefix, whatever has arrived:
/// while this transaction is in flight it is sent behind it.
/// `delivered(index, consumed)` names a read whose buffer holds its final
/// bytes: a hit once cached() copied it, with the read-ahead it consumed
/// (also returned), and a miss once the engine verified and copied it.
/// Nothing writes a delivered buffer again, whatever the outcome.
pub(crate) unsafe fn demand_batch(
    reader: *mut Reader,
    reads: &[DemandRead],
    mut pending: Option<crate::client_read_batch::Pending>,
    mut successor: impl FnMut() -> Option<Vec<DemandRead>>,
    mut delivered: impl FnMut(usize, u64),
) -> (
    Outcome,
    [u64; protocol::TLShareReadBatchMaximum as usize],
    Option<crate::client_read_batch::Pending>,
) {
    // SAFETY: retained family and exclusive foreground lane ownership.
    let owner = unsafe { &*reader };
    let _monitor = owner.session.monitor();
    // SAFETY: lane monitor protects immutable transport snapshots.
    let r = unsafe { Runtime::new(reader) };
    let mut consumed = [0; protocol::TLShareReadBatchMaximum as usize];
    let mut phases = crate::read_profile::BatchPhases::default();
    let mut error = None;
    let mut next_pending = None;
    let mut cached_only = false;
    let result = (|| -> Result<(), c_int> {
        if reads.is_empty() || reads.len() > consumed.len()
            // SAFETY: retained session/control; monitor excludes replacement.
            || unsafe { crate::session::RotorFSSessionFailed(owner.session()) || !owner.has_control() }
        {
            return Err(libc::EIO);
        }
        if pending.is_none() {
            cached_only = reads.iter().all(|read| {
                let entry = &read.entry;
                if entry.handle == 0
                    || entry.length == 0
                    || entry.length as u64 > protocol::TLSharePayloadBytes as u64
                    || read.buffer.is_null()
                    || entry.offset > read.size
                    || entry.length as u64 > read.size - entry.offset
                    || read.size > i64::MAX as u64
                {
                    return false;
                }
                let _condition = r.condition();
                // SAFETY: only already-published coverage qualifies. Checking
                // without selecting leaves the frontier where the sorted copies
                // below set it. A producer can publish other reserved banks; if
                // one recycles this coverage, the copy demands it through it.
                unsafe {
                    (&*r.core.cache).covers_file(entry.handle, entry.offset, entry.length as usize)
                }
            });
            if reads.len() == 1 && !cached_only {
                let _condition = r.condition();
                // A lone miss behind a stream range goes through that producer
                // like an ordinary read, never waiting on the whole range.
                // SAFETY: condition held for this single observation.
                cached_only = unsafe { (&*r.core.cache).producing() };
            }
        }
        // A direct transaction owns this lane's CQ from the join (or a primed
        // successor's reservation) through its final successor handoff.
        let _exclusive = (pending.is_some() || !cached_only).then(|| Exclusive::new(&r));
        if pending.is_none() && !cached_only {
            // SAFETY: the exclusive owner suppresses new speculative submissions;
            // join waits without holding the worker condition or any cache reference.
            let started = std::time::Instant::now();
            // SAFETY: retained worker and no condition held across the join.
            unsafe { worker::join(r.core.worker) };
            phases.join_ns = crate::read_profile::elapsed_ns(started);
            {
                let _condition = r.condition();
                // SAFETY: condition held after joining the only stream producer.
                let code = unsafe { worker::idle_error_locked(r.core.worker) };
                if code != 0 {
                    return Err(code);
                }
            }
        }
        let mut entries = Vec::with_capacity(reads.len());
        let mut indices = [0; protocol::TLShareReadBatchMaximum as usize];
        if pending.is_none() {
            let mut order = [0; protocol::TLShareReadBatchMaximum as usize];
            order
                .iter_mut()
                .enumerate()
                .for_each(|(index, slot)| *slot = index);
            let order = &mut order[..reads.len()];
            if cached_only {
                // Copy each file's entries in ascending offset order, so the
                // read-ahead a copy resumes recycles only banks behind the
                // frontier that copy set, not the group's later entries. A
                // producer chained from an earlier frontier can still recycle
                // one; cached() then fetches it. Other groups keep FIFO order:
                // their misses go on the wire in that order.
                order.sort_unstable_by_key(|&index| {
                    (reads[index].entry.handle, reads[index].entry.offset)
                });
            }
            for &index in order.iter() {
                let read = &reads[index];
                let entry = &read.entry;
                if entry.handle == 0 || entry.length == 0 || entry.length as u64 > protocol::TLSharePayloadBytes as u64
                || read.buffer.is_null() || entry.offset > read.size
                || entry.length as u64 > read.size - entry.offset
                || read.size > i64::MAX as u64
                // SAFETY: atomic revocation check before each cache copy.
                || unsafe { crate::session::RotorFSSessionFailed(owner.session()) }
                {
                    return Err(libc::EIO);
                }
                // SAFETY: sole foreground owner; selected projection never changes
                // an admitted producer handle or existing cache identities.
                unsafe { select_batch_read(&r, read) };
                let hit = {
                    let _condition = r.condition();
                    // SAFETY: bounded coverage walk, no borrow crosses I/O.
                    unsafe { (&*r.core.cache).covers(entry.offset, entry.length as usize) }
                };
                // A cache-only group lets its file's producer keep streaming. If
                // that producer still recycles coverage checked above (a window
                // far ahead, or another file's selection or read-ahead), cached()
                // waits for or demands it through the producer, never the CQ.
                if hit || cached_only {
                    let before = r.prefetched_read.get();
                    let started = std::time::Instant::now();
                    let success = r.cached(
                        entry.offset,
                        read.buffer,
                        entry.length as usize,
                        false,
                        &mut error,
                    );
                    phases.hit_copy_ns = phases
                        .hit_copy_ns
                        .saturating_add(crate::read_profile::elapsed_ns(started));
                    if !success {
                        return Err(libc::EIO);
                    }
                    consumed[index] = r.prefetched_read.get() - before;
                    // Published bytes were verified when they landed.
                    delivered(index, consumed[index]);
                } else {
                    crate::read_profile::record_cache_miss();
                    indices[entries.len()] = index;
                    entries.push(crate::protocol::ReadBatchEntry {
                        handle: entry.handle,
                        offset: entry.offset,
                        length: entry.length,
                    });
                }
            }
        } else {
            // A submitted successor contains every member: mixed cache groups
            // are left to the ordinary synchronous path.
            for (index, read) in reads.iter().enumerate() {
                indices[index] = index;
                entries.push(crate::protocol::ReadBatchEntry {
                    handle: read.entry.handle,
                    offset: read.entry.offset,
                    length: read.entry.length,
                });
            }
        }
        if entries.is_empty() {
            return Ok(());
        }
        // SAFETY: monitor and retained family own the immutable transport.
        let transport = unsafe { batch_transport(owner, &r) };
        // Every entry copies inside the engine as soon as its group verified,
        // while later groups (or a successor's first) are in flight.
        let mut outputs = [ptr::null_mut(); protocol::TLShareReadBatchMaximum as usize];
        for (output, &index) in outputs.iter_mut().zip(&indices[..entries.len()]) {
            *output = reads[index].buffer;
        }
        // The FIFO successor is collected and sent while this transaction is
        // in flight, once the server accepted it.
        let mut early = Early {
            owner,
            r: &r,
            transport: &transport,
            current: &entries,
            successor: &mut successor,
            next: &mut next_pending,
            collected: false,
        };
        let mut deliveries = Deliveries {
            indices: &indices[..entries.len()],
            delivered: &mut delivered,
        };
        let (banks, code) = if let Some(mut submitted) = pending.take() {
            if submitted.entries != entries {
                return Err(libc::EIO);
            }
            // SAFETY: this is the independent next lane owner; no old borrow
            // or monitor crossed the handoff and every bank remains reserved.
            // The coordinator retains each validated, disjoint output.
            let code = unsafe {
                crate::client_read_batch::finish(
                    &transport,
                    &r,
                    &mut submitted,
                    &outputs[..entries.len()],
                    &mut early,
                    &mut deliveries,
                )
            };
            phases = submitted.phases;
            (submitted.banks, code)
        } else {
            let banks = {
                let _condition = r.condition();
                // SAFETY: atomic demand-only reservation without a producer.
                unsafe { (&mut *r.core.cache).reserve_batch(entries.len()) }.ok_or(libc::EIO)?
            };
            crate::read_profile::record_range(false, entries.iter().map(|e| e.length as u64).sum());
            // SAFETY: all reserved banks stay owned until copies or QP teardown;
            // every output was validated above and outlives the transaction.
            let code = unsafe {
                crate::client_read_batch::read(
                    &transport,
                    &r,
                    owner.accounting.next(),
                    &entries,
                    &banks[..entries.len()],
                    &outputs[..entries.len()],
                    &mut phases,
                    &mut early,
                    &mut deliveries,
                )
            };
            (banks, code)
        };
        let collected = early.collected;
        if code != 0 {
            return Err(code);
        }
        {
            let _condition = r.condition();
            // SAFETY: final ACK and every receive retired; publish captured
            // entry identities atomically, never the mutable selected handle.
            if !unsafe { (&mut *r.core.cache).finish_batch(&entries, &banks[..entries.len()]) } {
                return Err(libc::EIO);
            }
        }
        // The final ACK has retired. If no successor was collected while this
        // transaction ran, admit at most one already-prepared FIFO successor
        // while these Ready banks remain explicitly owned.
        if !collected && let Some(next) = successor() {
            // SAFETY: this same lane owner validates/reserves the next cohort;
            // its coordinator retains every input even after a partial submit.
            unsafe { prime_batch(owner, &r, &transport, &next, &mut next_pending, None) }?;
        }
        if let Some(pending) = &mut next_pending {
            // SAFETY: every copy of this transaction completed; this is still
            // the sole lane/CQ owner. Never read payload or wait inside early
            // progress.
            let code = unsafe { crate::client_read_batch::progress(&transport, &r, pending) };
            if code != 0 {
                return Err(code);
            }
        }
        {
            let _condition = r.condition();
            // SAFETY: all old CPU copies ended; successor ownership is separate.
            unsafe { (&mut *r.core.cache).release_batch(&banks[..entries.len()]) };
        }
        Ok(())
    })();
    let result = result.and_then(|()| {
        // SAFETY: final atomic revocation check, including all-hit groups.
        if unsafe { crate::session::RotorFSSessionFailed(owner.session()) } {
            Err(libc::EIO)
        } else {
            Ok(())
        }
    });
    if let Some(mut unconsumed) = pending {
        // An observed revocation can reject this owner before it resumes the
        // successor. Keep phase work already done by the earlier copy owner.
        phases = std::mem::take(&mut unconsumed.phases);
        crate::read_profile::record_dma_wait(phases.receive_ns);
    }
    if let Err(code) = result {
        // SAFETY: lane monitor is held. Publish failure without destroying any
        // family resource. Reservations and posted receives stay quarantined
        // until the final family release, outside volume locks.
        owner
            .session
            .defer_failure(!unsafe { owner.transport_failed() });
        {
            let _condition = r.condition();
            // SAFETY: suppress unsolicited-byte/EOF events until terminal stop;
            // stop balances this suspension after all borrowers have returned.
            unsafe { owner.watch().pending_locked(true) };
        }
        if error.is_none() {
            error = r.error(Some(c"RDMA read batch failed"), code);
        }
    }
    crate::read_profile::record_batch(reads.len(), result.is_err(), &phases);
    (outcome(result.is_ok(), error), consumed, next_pending)
}

unsafe fn batch_transport(owner: &Reader, r: &Runtime) -> crate::client_read::ReadContext {
    // SAFETY: caller owns lane monitor and retained family transport.
    unsafe {
        crate::client_read::ReadContext {
            control: owner.client(),
            slab: r.transport.slab,
            slab_bytes: r.transport.data,
            slot_bytes: (*r.core.metadata).slot,
            maximum_retries: (*r.core.metadata).retries,
        }
    }
}

/// Names the engine's delivered entries by their `reads` index.
struct Deliveries<'a, D> {
    indices: &'a [usize],
    delivered: &'a mut D,
}
impl<D: FnMut(usize, u64)> crate::client_read_batch::Delivery for Deliveries<'_, D> {
    fn delivered(&mut self, first: usize, end: usize) {
        for &index in &self.indices[first..end] {
            (self.delivered)(index, 0);
        }
    }
}

/// Hands the lane's FIFO successor to the server while this transaction runs.
struct Early<'a, F> {
    owner: &'a Reader,
    r: &'a Runtime,
    transport: &'a crate::client_read::ReadContext,
    /// Not yet published: a successor overlapping it waits for the ACK.
    current: &'a [crate::protocol::ReadBatchEntry],
    successor: &'a mut F,
    next: &'a mut Option<crate::client_read_batch::Pending>,
    /// The FIFO handed over its successor jobs: never collect again.
    collected: bool,
}
impl<F: FnMut() -> Option<Vec<DemandRead>>> crate::client_read_batch::Successor for Early<'_, F> {
    fn request(&mut self, follows: u64, remaining: usize) -> Result<(), c_int> {
        if let Some(pending) = self.next.as_mut() {
            // Only an absorbed successor is unsent: it goes again.
            if pending.sent {
                return Ok(());
            }
            // SAFETY: the same lane owner, whose transaction the server
            // accepted; the coordinator retains the successor's inputs.
            return match unsafe {
                crate::client_read_batch::request(
                    self.transport,
                    self.r,
                    pending,
                    follows,
                    remaining,
                )
            } {
                0 => Ok(()),
                code => Err(code),
            };
        }
        if self.collected {
            return Ok(());
        }
        let Some(reads) = (self.successor)() else {
            return Ok(());
        };
        self.collected = true;
        let overlaps = reads.iter().any(|read| {
            let (offset, end) = (
                read.entry.offset,
                read.entry.offset + read.entry.length as u64,
            );
            self.current.iter().any(|entry| {
                entry.handle == read.entry.handle
                    && entry.offset < end
                    && offset < entry.offset + entry.length as u64
            })
        });
        if overlaps {
            // An ordinary successor, which finds these bytes once published.
            return Ok(());
        }
        // SAFETY: the same lane owner, whose transaction the server accepted;
        // its coordinator retains every collected input, even after an error.
        unsafe {
            prime_batch(
                self.owner,
                self.r,
                self.transport,
                &reads,
                self.next,
                Some((follows, remaining)),
            )
        }
    }
    fn post_first(&mut self) -> Result<(), c_int> {
        match self.next.as_mut() {
            Some(pending) if pending.sent && !pending.posted => {
                // SAFETY: every receive of the pass ahead retired: nothing
                // else can reach these banks first.
                match unsafe {
                    crate::client_read_batch::post_first(self.transport, self.r, pending)
                } {
                    0 => Ok(()),
                    code => Err(code),
                }
            }
            _ => Ok(()),
        }
    }
    fn absorb(&mut self) -> Result<(), c_int> {
        let Some(pending) = self.next.as_mut() else {
            return Ok(());
        };
        let accounting = &self.owner.accounting;
        // SAFETY: the same lane owner; the successor's frames land in its
        // posted first group before the retried suffix.
        match unsafe {
            crate::client_read_batch::absorb(self.transport, self.r, pending, || accounting.next())
        } {
            0 => Ok(()),
            code => Err(code),
        }
    }
}

/// `follows` names the transaction in flight and how many of its pass's
/// frames are still to land: the successor is sent behind it, its first
/// receives posted first only once that pass retired (`remaining` 0).
/// Otherwise it is submitted as a standalone BATCH.
unsafe fn prime_batch(
    owner: &Reader,
    r: &Runtime,
    transport: &crate::client_read::ReadContext,
    reads: &[DemandRead],
    next_pending: &mut Option<crate::client_read_batch::Pending>,
    follows: Option<(u64, usize)>,
) -> Result<(), c_int> {
    // Only all-miss groups use early submission. Hits/mixed requests remain an
    // ordinary independent successor, without skipping the FIFO head.
    if reads.is_empty() || reads.len() > protocol::TLShareReadBatchMaximum as usize {
        return Ok(());
    }
    let mut entries = Vec::with_capacity(reads.len());
    for read in reads {
        let entry = &read.entry;
        if entry.handle == 0
            || entry.length == 0
            || entry.length as u64 > protocol::TLSharePayloadBytes as u64
            || read.buffer.is_null()
            || entry.offset > read.size
            || entry.length as u64 > read.size - entry.offset
            || read.size > i64::MAX as u64
        {
            return Err(libc::EIO);
        }
        // SAFETY: same foreground owner and short condition, no old bank borrow.
        unsafe { select_batch_read(r, read) };
        let hit = {
            let _condition = r.condition();
            // SAFETY: coverage checks only; no successor outputs copied yet.
            unsafe { (&*r.core.cache).covers(entry.offset, entry.length as usize) }
        };
        if hit {
            return Ok(());
        }
        entries.push(crate::protocol::ReadBatchEntry {
            handle: entry.handle,
            offset: entry.offset,
            length: entry.length,
        });
    }
    // SAFETY: check revocation before posting any successor receive.
    if unsafe { crate::session::RotorFSSessionFailed(owner.session()) } {
        return Err(libc::EIO);
    }
    let banks = {
        let _condition = r.condition();
        // SAFETY: held old Ready banks and the in-flight transaction's reserved
        // banks are excluded from this atomic reservation.
        unsafe { (&mut *r.core.cache).reserve_batch(entries.len()) }
    };
    let banks = match banks {
        Some(banks) => banks,
        // While a transaction is in flight its banks may leave too few free:
        // the collected jobs stay an ordinary successor.
        None if follows.is_some() => return Ok(()),
        None => return Err(libc::EIO),
    };
    for _ in &entries {
        crate::read_profile::record_cache_miss();
    }
    crate::read_profile::record_range(false, entries.iter().map(|e| e.length as u64).sum());
    let mut pending = crate::client_read_batch::Pending {
        id: owner.accounting.next(),
        entries,
        banks,
        phases: crate::read_profile::BatchPhases::default(),
        received: 0,
        receive: crate::verbs::ReceiveProgress::default(),
        sent: false,
        posted: false,
        refusal: 0,
    };
    // SAFETY: any partial post/send keeps every bank owned until final cleanup;
    // caller errors the whole cohort and its collected successor on failure.
    let code = unsafe {
        match follows {
            Some((follows, remaining)) => {
                crate::client_read_batch::request(transport, r, &mut pending, follows, remaining)
            }
            None => crate::client_read_batch::submit(transport, r, &mut pending),
        }
    };
    *next_pending = Some(pending);
    if code != 0 {
        // No fall back after a partial post. Banks stay quarantined and queued
        // successor requests still hold family leases through terminal retirement.
        return Err(code);
    }
    Ok(())
}

unsafe fn select_batch_read(r: &Runtime, read: &DemandRead) {
    // SAFETY: caller holds the lane monitor; short condition protects cache.
    unsafe {
        if (*r.core.metadata).active.load(Ordering::Relaxed) != read.entry.handle {
            (*r.core.metadata)
                .active
                .store(read.entry.handle, Ordering::Relaxed);
            crate::read_profile::record_handle_switch(0);
        }
        worker::select(
            r.core.worker,
            read.entry.handle,
            read.size,
            read.entry.offset,
            read.ahead,
        );
        (*r.core.metadata)
            .file_size
            .store(read.size, Ordering::Relaxed);
    }
}

pub(crate) unsafe fn demand_policy(
    reader: *const Reader,
    handle: u64,
    offset: u64,
    length: usize,
) -> super::policy::Policy {
    // SAFETY: retained primary; history is independent from mutable lane state.
    unsafe { &*reader }
        .read_history
        .lock()
        .unwrap()
        .observe(handle, offset, length)
}
pub(crate) unsafe fn demand_credit(
    reader: *const Reader,
    handle: u64,
    policy: super::policy::Policy,
    bytes: u64,
) {
    // SAFETY: retained primary; late results cannot credit a replacement run.
    unsafe { &*reader }
        .read_history
        .lock()
        .unwrap()
        .consumed(handle, policy.run, bytes);
}
pub(crate) unsafe fn demand_queued(reader: *const Reader, handle: u64, streaming: bool) {
    // SAFETY: retained family; no platform callback or monitor acquisition.
    unsafe { worker::demand_admit(ptr::from_ref((&*reader).worker.as_ref()), handle, streaming) };
}
pub(crate) unsafe fn demand_retired(
    reader: *const Reader,
    handle: u64,
    streaming: bool,
    success: bool,
) {
    // SAFETY: family remains retained after foreground copying has returned.
    unsafe {
        worker::demand_finished(
            ptr::from_ref((&*reader).worker.as_ref()),
            handle,
            streaming,
            success,
        )
    };
}

pub(crate) unsafe fn demand_finished(reader: *const Reader, length: usize) {
    // SAFETY: the request retains the primary through completion; counting
    // touches only its page, no transport configuration.
    unsafe { &*reader }.telemetry.add_read(length);
}
/// One stream range, on the worker's executor: its error, zero on success,
/// and the failure's text.
pub(crate) unsafe fn stream(
    reader: *mut Reader,
    handle: u64,
    offset: u64,
    length: u64,
) -> (c_int, Option<&'static CStr>) {
    // SAFETY: the stream job holds the native owner, and so the reader,
    // through stream completion.
    let r = unsafe { Runtime::new(reader) };
    // SAFETY: retained reader; ID allocation is atomic and precedes validation.
    let id = unsafe { (*r.core.reader).accounting.next() };
    let bank_bytes = protocol::TLRangeDepth as u64 * protocol::TLRangePayloadBytes as u64;
    if length == 0 || length > crate::cache::TLRemoteReaderRangeBankCount as u64 * bank_bytes {
        return (libc::EINVAL, Some(c"invalid RDMA read range"));
    }
    let count = length.div_ceil(bank_bytes) as u32;
    let mut banks = [0; crate::cache::TLRemoteReaderRangeBankCount as usize];
    if !r.reserve(banks.as_mut_ptr(), count) {
        return (libc::EIO, Some(c"RDMA range has no complete reservation"));
    }
    // SAFETY: admitted worker owns the copied handle until its transaction ends.
    // Metadata barriers join it before close/rebind. Registered resources live
    // through complete transaction; no Rust cache reference spans DMA/callbacks.
    let code = unsafe {
        // Copy only immutable configuration fields. A foreground file switch
        // may update `active` while this worker runs, so no shared reference to
        // the entire metadata state may cover this transaction.
        let transport = crate::client_read::ReadContext {
            control: (*r.core.reader).client(),
            slab: r.transport.slab,
            slab_bytes: r.transport.data,
            slot_bytes: (*r.core.metadata).slot,
            maximum_retries: (*r.core.metadata).retries,
        };
        crate::client_read::read(
            &transport,
            &r,
            id,
            handle,
            offset,
            length as usize,
            &banks[..count as usize],
        )
    };
    if code != 0 {
        r.release_banks(banks.as_ptr(), count);
        return (code, Some(c"RDMA read stream failed"));
    }
    (0, None)
}
impl crate::client_read::ReadState for Runtime {
    fn ready(&self) -> c_int {
        // SAFETY: the admitted producer's context stays live through worker
        // return.
        unsafe { crate::verbs::ready(&self.transport) }
    }
    fn post(&self, id: u64, sequence: u64, bank: u32, lengths: &[u32]) -> c_int {
        // SAFETY: admitted producer owns registered slots through DMA retirement.
        unsafe { crate::verbs::post_receives(&self.transport, id, sequence, bank, lengths) }
    }
    fn poll(&self, id: u64, first_sequence: u64, lengths: &[u32]) -> c_int {
        // SAFETY: sole CQ consumer; resources remain stable through worker return.
        unsafe { crate::verbs::poll_receives(&self.transport, id, first_sequence, lengths) }
    }
    fn poll_progress(
        &self,
        id: u64,
        first_sequence: u64,
        lengths: &[u32],
        progress: &mut crate::verbs::ReceiveProgress,
        wait: bool,
        until: usize,
    ) -> c_int {
        // SAFETY: same exclusive lane owner; progress owns only bounded values.
        unsafe {
            crate::verbs::poll_receive_progress(
                &self.transport,
                id,
                first_sequence,
                lengths,
                progress,
                wait,
                until,
            )
        }
    }
    fn uplink(&self, frame: &mut crate::protocol::Uplink, starts: bool) -> c_int {
        // SAFETY: the admitted lane owner retains its reader, whose uplink
        // state, accounting and control outlive this synchronous send.
        let reader = unsafe { &*self.core.reader };
        // SAFETY: this owner holds the lane's CQ; transport binds its control.
        unsafe {
            crate::uplink::send(&reader.uplink, &self.transport, frame, starts, || {
                reader.accounting.next()
            })
        }
    }
    fn publish(&self, bank: u32, offset: u64, length: u32) -> bool {
        let _condition = self.condition();
        // SAFETY: condition serializes publication after DMA retirement. No
        // cache reference lives across the notify.
        let published = unsafe {
            cache::publish_bank(
                self.core.cache,
                bank,
                offset,
                length,
                (*worker::stop_flag(self.core.worker)).load(Ordering::Acquire),
            )
        };
        self.worker().condition().notify();
        published
    }
    fn discard(&self, bank: u32) {
        self.release_banks(&bank, 1);
    }
    fn rearm(&self, banks: &[u32]) -> bool {
        let _condition = self.condition();
        // SAFETY: locked cache and immutable bounded list of unpublished banks.
        unsafe { cache::rearm_banks(self.core.cache, banks.as_ptr(), banks.len() as u32) }
    }
}
impl Runtime {
    fn drain(&self) {
        // SAFETY: metadata/write/close owns the primary operation barrier; no
        // history borrow or lock survives stream joins or native callbacks.
        unsafe { &*self.core.reader }
            .read_history
            .lock()
            .unwrap()
            .reset();
        // SAFETY: primary monitor/exclusive owner held. The snapshot retains
        // every child through recursive drain, without borrowing mutable state.
        let family = unsafe { (&*self.core.reader).family() };
        for child in family.children.iter() {
            // SAFETY: snapshot owns child; primary excludes family operations.
            unsafe { Runtime::new(child.reader) }.drain();
        }
        let facts = self.facts();
        if facts.tcp {
            // SAFETY: TCP has one synchronous owner under this monitor. Mutating
            // metadata and writes invalidate every tag because handles may alias.
            unsafe { (&mut *(*self.core.reader).tcp_cache.get()).invalidate() };
        }
        if !facts.stream {
            return;
        }
        // SAFETY: the worker joins before the copy view is reset; joining from
        // its own executor returns at once.
        unsafe {
            worker::worker_drain_reset(self.core.worker);
            *self.core.copy = CopyView {
                offset: 0,
                length: 0,
                bank: 0,
            };
        }
    }
}
pub(super) unsafe fn drain(reader: *mut Reader) {
    // SAFETY: retained owner under its monitor, no competing foreground jobs.
    unsafe { Runtime::new(reader) }.drain();
}

/// The volume has fenced existing reads and prevents new reads for this handle.
/// The metadata monitor pins membership without taking data operation monitors;
/// unrelated foreground jobs retain their owned banks while conditions change tags.
/// The path without a metadata sibling also takes the primary monitor.
pub(crate) unsafe fn retire_handle(reader: *mut Reader, handle: u64) -> Result<(), Failure> {
    // SAFETY: retained primary; mutex-protected membership returns owned leases.
    let owner = unsafe { &*reader };
    let sibling = owner.metadata_control.attached();
    let _primary = (!sibling).then(|| owner.session.monitor());
    let (result, binding) = {
        let _metadata = owner.metadata_control.monitor();
        let binding = owner.metadata_control.binding();
        // SAFETY: owned snapshot; metadata monitor excludes binding replacement.
        let family = unsafe { owner.family() };
        let mut code = 0;
        for index in 0..=family.children.len() {
            // SAFETY: target file fenced; unrelated lane banks remain owned.
            let lane = unsafe { &*family.reader(index) };
            // SAFETY: target foreground reads are fenced; helper joins only its producer.
            let error = unsafe { worker::retire_handle(lane.storage().worker, handle) };
            if code == 0 {
                code = error;
            }
            lane.read_history.lock().unwrap().forget(handle);
            // SAFETY: TCP has no metadata sibling or auxiliary lanes, so this
            // path owns its primary monitor; RDMA never accesses this cache.
            if unsafe { (*lane.metadata.get()).tcp } {
                // SAFETY: the same monitor excludes a synchronous TCP fill/copy.
                unsafe { (&mut *lane.tcp_cache.get()).forget(handle) };
            }
        }
        if code != 0 {
            owner.session.defer_failure(true);
        }
        let result = if sibling {
            owner
                .session
                .ensure_metadata(protocol::TLShareOperationClose)
        } else {
            // The sibling-less and TCP path holds the primary monitor; no sibling borrow.
            owner.session.ensure_locked(protocol::TLShareOperationClose)
        };
        (result, binding)
    };
    if result.is_err() && sibling {
        // SAFETY: metadata guard ended before terminal lifecycle coordination.
        unsafe { crate::metadata_control::finish_failure(owner, binding) };
    }
    result
}
