//! Read admission, fixed transport selection, lane binding, cache consumption
//! and worker range ownership. A read's errors are plain values; an RDMA
//! lane's reads travel in cells, through its port to the Agent (the stream
//! read of cells/port_read.rs, the batch read with its successor of
//! cells/port_batch.rs).
use super::*;
use crate::{
    cache::{self, Cache, CopyView},
    cells::{pool::Pool, port_batch, port_io, port_read},
    lanes,
    worker::{self, Worker},
};
pub(crate) use port_batch::Pending;
use std::{
    cell::Cell,
    ffi::CStr,
    sync::{Arc, MutexGuard, atomic::Ordering},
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
    /// The lane's port, held through the operation: the transport's slab is
    /// the port's region.
    port: Option<Arc<Port>>,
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
        let port = owner.port();
        // SAFETY: the fixed control is stable through this admitted
        // operation, and the runtime holds the port beside the context.
        let transport = unsafe { owner.verbs(port.as_deref()) };
        Self {
            port,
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
    /// The lane's slot pool, over its transport's slab: none without a slab
    /// that holds the lane's slots.
    fn pool(&self) -> Option<Arc<Pool>> {
        let _lock = self.condition();
        // SAFETY: condition serializes cache; the transport's slab is the
        // lane's through this operation.
        unsafe {
            (&mut *self.core.cache).pool(
                self.transport.slab,
                self.transport.data,
                self.transport.slot,
            )
        }
    }
    /// What one operation borrows of the lane: its port, the lane's control
    /// for the doorbell, the `pool` over the port's slab, `doorbell`, which
    /// draws a ring's request ID as a request's is drawn, and `live`, what
    /// the port's waits ask of the lane (`port_io::liveness`). None for a
    /// lane with no port, or no control.
    ///
    /// # Safety
    /// The transport's control is null or live as long as the result is
    /// used.
    unsafe fn lend<'a>(
        &'a self,
        pool: &'a Pool,
        doorbell: &'a dyn Fn() -> u64,
        live: &'a dyn Fn() -> c_int,
    ) -> Option<port_io::Io<'a>> {
        // SAFETY: the caller's contract.
        unsafe { lend(self.port.as_deref(), &self.transport, pool, doorbell, live) }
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
    fn prepare_selected(
        &self,
        select: Option<(&DemandRead, bool)>,
        offset: u64,
        length: usize,
        error: &mut Option<Failure>,
    ) -> bool {
        let code = match select {
            Some((read, reselect)) => {
                // SAFETY: foreground monitor serializes pinned view; worker
                // acquires its condition internally and retains no mutable
                // borrow while waiting.
                unsafe {
                    worker::select_and_prepare(
                        self.core.worker,
                        read.entry.handle,
                        read.size,
                        offset,
                        read.ahead,
                        length,
                        reselect,
                        self.core.copy,
                    )
                }
            }
            None => {
                // SAFETY: foreground monitor serializes pinned view; worker
                // acquires its condition internally and retains no mutable
                // borrow while waiting.
                unsafe {
                    worker::prepare(
                        self.core.worker,
                        self.file_size(),
                        offset,
                        length,
                        self.core.copy,
                    )
                }
            }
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
        self.pinned(offset, Some(buffer), length, terminal, error)
    }
    /// `cached` for a run of entries, each `(offset, buffer, length)`
    /// starting where the one before ends. Copies the entries that lie whole
    /// in the pinned bank directly on the lane thread and credits the whole
    /// run under one condition lock. For non-trailing runs (`has_misses` or
    /// more entries after this bank), invokes `on_delivered(k, fresh)` as soon
    /// as each entry's copy finishes (and after `credit_run` for the run's
    /// last entry), overlapping FSKit replies with subsequent copies. Writes
    /// each entry's consumed read-ahead bytes into `consumed[..together]` and
    /// accumulates prepare/copy/credit time into `copy_ns`.
    #[allow(clippy::too_many_arguments)]
    fn cached_run(
        &self,
        select: Option<(&DemandRead, bool)>,
        run: &[(u64, *mut u8, usize)],
        consumed: &mut [u64],
        remaining: usize,
        has_misses: bool,
        copy_ns: &mut u64,
        error: &mut Option<Failure>,
        mut on_delivered: impl FnMut(usize, u64),
    ) -> Option<usize> {
        let started = std::time::Instant::now();
        let (offset, buffer, length) = run[0];
        let facts = self.facts();
        let file_size = select.map_or_else(|| self.file_size(), |(read, _)| read.size);
        if !facts.control
            || !facts.qp
            || buffer.is_null()
            || offset > file_size
            || length as u64 > file_size - offset
        {
            *error = self.error(Some(c"invalid or disconnected remote read"), libc::EINVAL);
            *copy_ns = copy_ns.saturating_add(crate::read_profile::elapsed_ns(started));
            return None;
        }
        if !self.prepare_selected(select, offset, length, error) {
            *copy_ns = copy_ns.saturating_add(crate::read_profile::elapsed_ns(started));
            return None;
        }
        // SAFETY: as `pinned`: the monitor serializes the pin, and the
        // view is a copy that borrows no cache state.
        let view = unsafe { *self.core.copy };
        let held = |&(offset, _, length): &(u64, *mut u8, usize)| {
            offset
                .checked_sub(view.offset)
                .is_some_and(|at| at + length as u64 <= u64::from(view.length))
        };
        let together = run.iter().take_while(|entry| held(entry)).count();
        let transport = &self.transport;
        let port = self.port.as_deref();
        if together > 0 {
            // When this run finishes an all-hit group with no misses queued for
            // the wire, let run_lane retire and reply to these jobs together
            // right after releasing the monitor instead of spawning one GCD
            // reply job per entry.
            let trailing = !has_misses && together == remaining;
            let mut consumed_rel = view.consumed;
            let mut total_consumed = 0_u64;
            let mut total_length = 0_usize;
            let mut copy_started = started;
            for (k, &(entry_offset, entry_buffer, entry_length)) in
                run[..together].iter().enumerate()
            {
                // SAFETY: the bank stays pinned until this owner prepares
                // another, so every entry's bytes are final while copied;
                // the caller validated disjoint writable buffers.
                if !unsafe {
                    cache::copy_bytes(
                        &view,
                        port,
                        transport.slab,
                        transport.data,
                        transport.slot,
                        entry_offset,
                        entry_buffer,
                        entry_length,
                    )
                } {
                    if k > 0 {
                        self.credit_run(offset, total_length, total_consumed);
                    }
                    *error = self.error(Some(c"invalid cached RDMA payload"), libc::EPROTO);
                    *copy_ns =
                        copy_ns.saturating_add(crate::read_profile::elapsed_ns(copy_started));
                    return None;
                }
                if k > 0 {
                    crate::read_profile::record_cache_hit();
                }
                let fresh = if consumed_rel == u32::MAX {
                    0
                } else {
                    let start_rel = (entry_offset - view.offset) as u32;
                    let end_rel = start_rel + entry_length as u32;
                    let fresh = end_rel.saturating_sub(start_rel.max(consumed_rel));
                    consumed_rel = consumed_rel.max(end_rel);
                    u64::from(fresh)
                };
                consumed[k] = fresh;
                total_consumed += fresh;
                total_length += entry_length;
                if !trailing && k + 1 < together {
                    *copy_ns =
                        copy_ns.saturating_add(crate::read_profile::elapsed_ns(copy_started));
                    on_delivered(k, fresh);
                    copy_started = std::time::Instant::now();
                }
            }
            self.credit_run(offset, total_length, total_consumed);
            *copy_ns = copy_ns.saturating_add(crate::read_profile::elapsed_ns(copy_started));
            if !trailing {
                on_delivered(together - 1, consumed[together - 1]);
            }
            return Some(together);
        }
        // `run[0]` straddles a bank boundary: copy the prefix held by the
        // already-pinned first bank, then finish the tail across subsequent
        // banks through `cached`.
        let available = view
            .offset
            .checked_add(u64::from(view.length))
            .and_then(|end| end.checked_sub(offset));
        let first_count = available.map_or(0, |n| length.min(n as usize));
        if offset < view.offset
            || first_count == 0
            // SAFETY: bounded destination prefix and pinned bank.
            || !unsafe {
                cache::copy_bytes(
                    &view,
                    port,
                    transport.slab,
                    transport.data,
                    transport.slot,
                    offset,
                    buffer,
                    first_count,
                )
            }
        {
            *error = self.error(Some(c"invalid cached RDMA payload"), libc::EPROTO);
            *copy_ns = copy_ns.saturating_add(crate::read_profile::elapsed_ns(started));
            return None;
        }
        let before = self.prefetched_read.get();
        self.credit(offset, first_count, offset + first_count as u64);
        if first_count < length {
            // SAFETY: caller validated `buffer` holds `length` writable bytes.
            let rest = unsafe { buffer.add(first_count) };
            if !self.cached(
                offset + first_count as u64,
                rest,
                length - first_count,
                false,
                error,
            ) {
                *copy_ns = copy_ns.saturating_add(crate::read_profile::elapsed_ns(started));
                return None;
            }
        }
        let fresh = self.prefetched_read.get() - before;
        consumed[0] = fresh;
        *copy_ns = copy_ns.saturating_add(crate::read_profile::elapsed_ns(started));
        if has_misses || remaining > 1 {
            on_delivered(0, fresh);
        }
        Some(1)
    }
    /// Accounts for a contiguous run of entries copied from the single pinned
    /// bank under one condition lock and lets read-ahead continue once for the
    /// whole run.
    fn credit_run(&self, offset: u64, length: usize, expected_consumed: u64) {
        let _lock = self.condition();
        // SAFETY: short value mutation ends before worker submit callback;
        // no mutable Rust borrow spans that callback or eventual job.
        unsafe {
            let fresh = cache::consumed(self.core.cache, offset, length);
            debug_assert_eq!(fresh, expected_consumed);
            self.prefetched_read.set(self.prefetched_read.get() + fresh);
            cache::read_progress(self.core.cache, offset + length as u64);
            worker::begin_locked(
                self.core.worker,
                self.file_size(),
                0,
                0,
                cache::RotorFSCachePrefetch as u32,
            );
        }
    }
    /// The bytes from `offset`, a bank at a time: pins the bank, copies its
    /// part into `buffer`, when there is one, and accounts for it.
    fn pinned(
        &self,
        offset: u64,
        buffer: Option<*mut u8>,
        length: usize,
        terminal: bool,
        error: &mut Option<Failure>,
    ) -> bool {
        let facts = self.facts();
        if !facts.control
            || !facts.qp
            || buffer.is_some_and(|buffer| buffer.is_null())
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
                || buffer.is_some_and(|buffer| !unsafe {
                    cache::copy_bytes(
                        &view, self.port.as_deref(), transport.slab, transport.data,
                        transport.slot, current, buffer.add(completed), count,
                    )
                })
            {
                *error = self.error(Some(c"invalid cached RDMA payload"), libc::EPROTO);
                if terminal {
                    self.fail();
                }
                return false;
            }
            completed += count;
            self.credit(current, count, offset + completed as u64);
        }
        true
    }
    /// Accounts for `count` bytes copied from the pinned bank at `current`,
    /// with the read done as far as `progress`, and lets read-ahead go on.
    fn credit(&self, current: u64, count: usize, progress: u64) {
        let _lock = self.condition();
        // SAFETY: short value mutation ends before worker submit callback;
        // no mutable Rust borrow spans that callback or eventual job.
        unsafe {
            self.prefetched_read
                .set(self.prefetched_read.get() + cache::consumed(self.core.cache, current, count));
            cache::read_progress(self.core.cache, progress);
            worker::begin_locked(
                self.core.worker,
                self.file_size(),
                0,
                0,
                cache::RotorFSCachePrefetch as u32,
            );
        }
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
    next_page: Option<u64>,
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
    if let Some(offset) = next_page {
        r.worker().plan_page(offset, parts[0].2);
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
    mut pending: Option<Pending>,
    mut successor: impl FnMut() -> Option<Vec<DemandRead>>,
    mut delivered: impl FnMut(usize, u64),
) -> (
    Outcome,
    [u64; protocol::TLShareReadBatchMaximum as usize],
    Option<Pending>,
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
        let valid_read = |read: &DemandRead| {
            let entry = &read.entry;
            entry.handle != 0
                && entry.length != 0
                && entry.length as u64 <= protocol::TLSharePayloadBytes as u64
                && !read.buffer.is_null()
                && entry.offset <= read.size
                && entry.length as u64 <= read.size - entry.offset
                && read.size <= i64::MAX as u64
        };
        if pending.is_none() && reads.iter().all(valid_read) {
            let _condition = r.condition();
            // SAFETY: condition held for this bounded coverage/producer check.
            // Checking without selecting leaves the frontier where the sorted
            // copies below set it. A producer can publish other reserved banks;
            // if one recycles this coverage, the copy demands it through it.
            let cache = unsafe { &*r.core.cache };
            cached_only = reads.iter().all(|read| {
                cache.covers_file(
                    read.entry.handle,
                    read.entry.offset,
                    read.entry.length as usize,
                )
            });
            if !cached_only && cache.producing() {
                // A lone miss behind a stream range, or a group whose uncovered
                // entries are already being fetched by the in-flight stream
                // range, waits bank-by-bank through that producer instead of
                // joining the entire 24 MiB range.
                cached_only = reads.len() == 1
                    || reads.iter().all(|read| {
                        cache.covers_file(
                            read.entry.handle,
                            read.entry.offset,
                            read.entry.length as usize,
                        ) || cache.producing_covers(
                            read.entry.handle,
                            read.entry.offset,
                            read.entry.length as usize,
                        )
                    });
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
            let mut selected: Option<(u64, u64, u64)> = None;
            let mut position = 0;
            while position < order.len() {
                let index = order[position];
                let read = &reads[index];
                let entry = &read.entry;
                if !valid_read(read)
                    // SAFETY: atomic revocation check before each cache copy.
                    || unsafe { crate::session::RotorFSSessionFailed(owner.session()) }
                {
                    return Err(libc::EIO);
                }
                let (select, hit) = if cached_only {
                    let key = (entry.handle, read.size, read.ahead);
                    let reselect = selected != Some(key);
                    if reselect {
                        // SAFETY: sole foreground owner; active/file_size are
                        // observational atomics paired with worker selection.
                        unsafe {
                            if (*r.core.metadata).active.load(Ordering::Relaxed) != entry.handle {
                                (*r.core.metadata)
                                    .active
                                    .store(entry.handle, Ordering::Relaxed);
                                crate::read_profile::record_handle_switch(0);
                            }
                            (*r.core.metadata)
                                .file_size
                                .store(read.size, Ordering::Relaxed);
                        }
                        selected = Some(key);
                    }
                    (Some((read, reselect)), true)
                } else {
                    // SAFETY: sole foreground owner; selected projection never
                    // changes an admitted producer handle or existing cache
                    // identities.
                    unsafe { select_batch_read(&r, read) };
                    let _condition = r.condition();
                    // SAFETY: bounded coverage walk, no borrow crosses I/O.
                    let hit =
                        unsafe { (&*r.core.cache).covers(entry.offset, entry.length as usize) };
                    (None, hit)
                };
                // A cache-only group lets its file's producer keep streaming. If
                // that producer still recycles coverage checked above (a window
                // far ahead, or another file's selection or read-ahead), cached()
                // waits for or demands it through the producer, never the CQ.
                if hit {
                    // The entries after this one that go on from it in the
                    // same file: one bank's worth of them copies directly on
                    // the lane thread and credits together under one condition
                    // lock.
                    let mut run =
                        [(0, ptr::null_mut(), 0); protocol::TLShareReadBatchMaximum as usize];
                    let mut count = 0;
                    let mut end = entry.offset;
                    for &next in &order[position..] {
                        let follower = &reads[next];
                        let next = &follower.entry;
                        if next.handle != entry.handle
                            || follower.size != read.size
                            || follower.ahead != read.ahead
                            || next.offset != end
                            || !valid_read(follower)
                        {
                            break;
                        }
                        run[count] = (next.offset, follower.buffer, next.length as usize);
                        count += 1;
                        end = next.offset + next.length as u64;
                    }
                    let mut run_consumed = [0_u64; protocol::TLShareReadBatchMaximum as usize];
                    let together = r.cached_run(
                        select,
                        &run[..count],
                        &mut run_consumed,
                        order.len() - position,
                        !entries.is_empty(),
                        &mut phases.hit_copy_ns,
                        &mut error,
                        |k, fresh| {
                            let member = order[position + k];
                            consumed[member] = fresh;
                            // Published bytes were verified when they landed.
                            delivered(member, fresh);
                        },
                    );
                    let Some(together) = together else {
                        return Err(libc::EIO);
                    };
                    for (k, &fresh) in run_consumed[..together].iter().enumerate() {
                        consumed[order[position + k]] = fresh;
                    }
                    position += together;
                } else {
                    crate::read_profile::record_cache_miss();
                    indices[entries.len()] = index;
                    entries.push(crate::protocol::ReadBatchEntry {
                        handle: entry.handle,
                        offset: entry.offset,
                        length: entry.length,
                    });
                    position += 1;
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
        // The batch's cells land in slots of the lane's pool: a lane
        // without a slab has none.
        let pool = r.pool().ok_or(libc::EINVAL)?;
        let doorbell = || owner.accounting.next();
        // SAFETY: the transport's stop flag, control and fence live through
        // this operation.
        let live = unsafe { port_io::liveness(&r.transport) };
        // SAFETY: monitor and retained family own the immutable transport.
        let transport = unsafe { r.lend(&pool, &doorbell, &live) }.ok_or(libc::EINVAL)?;
        // Every entry copies inside the engine as soon as its cells verified,
        // while later entries' cells (or a successor's) are in flight.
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
        // The slot of each of the batch's cells, by sequence, once its
        // closing ACK left.
        let mut slots = [0; port_batch::CELLS];
        let (banks, code) = if let Some(mut submitted) = pending.take() {
            if submitted.entries != entries {
                return Err(libc::EIO);
            }
            // SAFETY: this is the independent next lane owner; no old borrow
            // or monitor crossed the handoff and every bank remains reserved.
            // The coordinator retains each validated, disjoint output.
            let code = unsafe {
                port_batch::finish(
                    &transport,
                    &mut submitted,
                    &mut slots,
                    &outputs[..entries.len()],
                    &mut early,
                    &mut deliveries,
                )
            };
            phases = std::mem::take(&mut submitted.phases);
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
                port_batch::read(
                    &transport,
                    owner.accounting.next(),
                    &entries,
                    &banks[..entries.len()],
                    &mut slots,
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
            // SAFETY: the closing ACK left and the batch's slots are this
            // owner's; publish captured entry identities atomically, never
            // the mutable selected handle. Each bank takes its entry's slots.
            if !unsafe {
                (&mut *r.core.cache).finish_batch_resolved(
                    &entries,
                    &banks[..entries.len()],
                    &slots[..port_batch::table(&entries, entries.len() - 1).end],
                    r.port.as_deref(),
                )
            } {
                return Err(libc::EIO);
            }
        }
        // The closing ACK has left. If no successor was collected while this
        // transaction ran, admit at most one already-prepared FIFO successor
        // while these Ready banks remain explicitly owned.
        if !collected && let Some(next) = successor() {
            // SAFETY: this same lane owner validates/reserves the next cohort;
            // its coordinator retains every input even after a partial submit.
            unsafe { prime_batch(owner, &r, &transport, &next, &mut next_pending, false) }?;
        }
        if let Some(pending) = &mut next_pending {
            // Every copy of this transaction completed, and this is still
            // the sole lane owner. Early progress never reads payload or
            // waits.
            let code = port_batch::progress(&transport, pending);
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
        // family resource. Reservations, and the slots of the cells that
        // landed, stay quarantined until the final family release, outside
        // volume locks: the failed batch's request may still be open on the
        // lane, which the next handshake starts anew.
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

/// Names the engine's delivered entries by their `reads` index.
struct Deliveries<'a, D> {
    indices: &'a [usize],
    delivered: &'a mut D,
}
impl<D: FnMut(usize, u64)> port_batch::Delivery for Deliveries<'_, D> {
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
    transport: &'a port_io::Io<'a>,
    /// Not yet published: a successor overlapping it waits for the ACK.
    current: &'a [crate::protocol::ReadBatchEntry],
    successor: &'a mut F,
    next: &'a mut Option<Pending>,
    /// The FIFO handed over its successor jobs: never collect again.
    collected: bool,
}
impl<F: FnMut() -> Option<Vec<DemandRead>>> port_batch::Successor for Early<'_, F> {
    fn request(&mut self, _: u64, _: usize) -> Result<(), c_int> {
        // A successor that is present was sent when it was collected.
        if self.next.is_some() || self.collected {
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
        unsafe { prime_batch(self.owner, self.r, self.transport, &reads, self.next, true) }
    }
}

/// Reserves the banks of the lane's next batch and sends its REQUEST: on the
/// idle lane, or with `behind` while the transaction ahead of it is in
/// flight, whose cells the server sends first. The lane then has two
/// requests open, both batches: a stream READ never travels beside a batch,
/// since the cache admits no stream range while a batch holds a reservation.
unsafe fn prime_batch(
    owner: &Reader,
    r: &Runtime,
    transport: &port_io::Io,
    reads: &[DemandRead],
    next_pending: &mut Option<Pending>,
    behind: bool,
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
    // SAFETY: check revocation before sending any successor REQUEST.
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
        None if behind => return Ok(()),
        None => return Err(libc::EIO),
    };
    for _ in &entries {
        crate::read_profile::record_cache_miss();
    }
    crate::read_profile::record_range(false, entries.iter().map(|e| e.length as u64).sum());
    let mut pending = Pending::new(owner.accounting.next(), entries, banks);
    // A REQUEST that may have left keeps every bank owned until final
    // cleanup; the caller errors the whole cohort and its collected
    // successor on failure.
    let code = port_batch::submit(transport, &mut pending);
    *next_pending = Some(pending);
    if code != 0 {
        // No fall back after a REQUEST that may have left. Banks stay
        // quarantined and queued successor requests still hold family leases
        // through terminal retirement.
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
    let code = match r.pool() {
        // A lane without a slab has no slot for a cell.
        None => libc::EINVAL,
        // SAFETY: admitted worker owns the copied handle until its transaction ends.
        // Metadata barriers join it before close/rebind. Registered resources live
        // through complete transaction; no Rust cache reference spans DMA/callbacks.
        Some(pool) => unsafe {
            // SAFETY: the stream job holds the reader through return.
            let reader = &*r.core.reader;
            let doorbell = || reader.accounting.next();
            let live = port_io::liveness(&r.transport);
            match r.lend(&pool, &doorbell, &live) {
                // A lane without a port, or without a control to ring its
                // doorbell on, reads nothing.
                None => libc::EINVAL,
                Some(transport) => port_read::read(
                    &transport,
                    &r,
                    id,
                    handle,
                    offset,
                    length as usize,
                    &banks[..count as usize],
                ),
            }
        },
    };
    if code != 0 {
        // A failed read leaves its request open on the lane, which keeps the
        // slots of its unpublished cells. The worker publishes the failure,
        // so the session admits nothing more on this lane and ends, and the
        // next handshake starts the lane and its pool anew.
        r.release_banks(banks.as_ptr(), count);
        return (code, Some(c"RDMA read stream failed"));
    }
    (0, None)
}
impl port_read::ReadState for Runtime {
    fn ready(&self) -> c_int {
        // SAFETY: the admitted producer's context stays live through worker
        // return.
        unsafe { crate::verbs::ready(&self.transport) }
    }
    fn publish(&self, bank: u32, offset: u64, length: u32, slots: &[u16]) -> bool {
        // Resolve the Agent's link-slab handovers and validate cell headers
        // once off the worker condition lock, before publishing the bank.
        let resolved = cache::resolve_bank(self.port.as_deref(), slots, length);
        let _condition = self.condition();
        // SAFETY: condition serializes publication of cells that landed. No
        // cache reference lives across the notify.
        let published = unsafe {
            cache::publish_bank_resolved(
                self.core.cache,
                bank,
                offset,
                length,
                (*worker::stop_flag(self.core.worker)).load(Ordering::Acquire),
                slots,
                resolved,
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
    fn stage_next(&self) -> Option<port_read::StagedRange> {
        // SAFETY: stream job holds the reader/worker alive through return.
        let (range, banks, bank_count) = unsafe { self.worker().stage_next() }?;
        // SAFETY: retained reader; ID allocation is atomic and strictly ascending.
        let id = unsafe { (*self.core.reader).accounting.next() };
        Some(port_read::StagedRange {
            id,
            handle: range.handle,
            offset: range.offset,
            length: range.length,
            banks,
            bank_count,
        })
    }
    fn promote_staged(&self) -> bool {
        // SAFETY: stream job holds the reader/worker alive through return.
        unsafe { self.worker().promote_staged() }
    }
    fn abort_staged(&self) {
        // SAFETY: stream job holds the reader/worker alive through return.
        unsafe { self.worker().abort_staged() };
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
            *self.core.copy = CopyView::default();
        }
    }
}
pub(super) unsafe fn drain(reader: *mut Reader) {
    // SAFETY: retained owner under its monitor, no competing foreground jobs.
    unsafe { Runtime::new(reader) }.drain();
}
/// Whether every slot of the lane's pool is free, as a drain leaves it: no
/// bank holds a slot and no read left one with the lane. The lane holds
/// none of its own: the Agent's link has a pool of its own.
pub(super) unsafe fn drained(reader: *mut Reader) -> bool {
    // SAFETY: retained owner under its monitor, as for drain().
    let r = unsafe { Runtime::new(reader) };
    let _lock = r.condition();
    // SAFETY: condition serializes the cache.
    unsafe { (&*r.core.cache).idle() }
}
/// What a write on the lane borrows of it, as Runtime::lend lends a read.
pub(super) unsafe fn lend<'a>(
    port: Option<&'a Port>,
    context: &'a crate::verbs::Context,
    pool: &'a Pool,
    doorbell: &'a dyn Fn() -> u64,
    live: &'a dyn Fn() -> c_int,
) -> Option<port_io::Io<'a>> {
    Some(port_io::Io {
        port: port?,
        pool,
        // SAFETY: the caller's context, whose control is null or live as
        // long as the result.
        control: unsafe { context.control.as_ref() }?,
        doorbell,
        live,
    })
}
/// The lane's slot pool, for a write on the lane.
pub(super) unsafe fn pool(reader: *mut Reader) -> Option<Arc<Pool>> {
    // SAFETY: retained owner under its monitor, as for drain().
    unsafe { Runtime::new(reader) }.pool()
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
