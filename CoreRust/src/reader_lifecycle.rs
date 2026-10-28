//! Reader shutdown separates cancellation, worker completion, DMA retirement and
//! destruction. Native hands back the RDMA owner it held after the join.
use super::*;
use crate::{resources, worker};
use errno::{errno, set_errno};
use std::io::Write;
impl Reader {
    /// Retires the session's transport: cancels its channels, stops and
    /// invalidates every lane, joins the worker, retires the RDMA owner, its
    /// link watch and the control watch, and drops the control. The caller
    /// excludes foreground work; the reader and its native owner stay
    /// borrowed through return, which may be native deallocation.
    pub(crate) unsafe fn cleanup(&self) {
        // SAFETY: the caller's contract.
        unsafe { cleanup(ptr::from_ref(self).cast_mut()) };
    }
    pub(crate) unsafe fn cancel(&self) {
        // SAFETY: cancellation only shuts down I/O. The control allocation stays
        // owned until every worker and foreground operation has finished.
        // SAFETY: independently leased metadata control permits prompt shutdown
        // before lifecycle waits for its complete transaction monitor.
        unsafe { self.metadata_control.cancel() };
        // SAFETY: operation owner retains the primary control through cancellation.
        if let Some(control) = unsafe { self.client().control.as_ref() } {
            control.cancel();
        }
    }
}
unsafe fn cleanup(reader: *mut Reader) {
    // SAFETY: the reader is borrowed through the call, even from native
    // dealloc; null means partial native initialization. Nothing retains the
    // primary's native owner here.
    let Some(owner) = (unsafe { reader.as_ref() }) else {
        return;
    };
    // SAFETY: the operation monitor excludes synchronous TCP fills/copies;
    // retire cache storage even when this mounted reader survives failure.
    unsafe { *owner.tcp_cache.get() = super::tcp_read::Cache::default() };
    // Cancel before waiting: metadata may be waiting for its own control
    // read, in poll(2), which the shutdown wakes (control.rs).
    // SAFETY: short control slot returns an owned lease before shutdown.
    unsafe { owner.metadata_control.cancel() };
    // Primary→metadata excludes sibling transactions through all family teardown.
    let _metadata = owner.metadata_control.monitor();
    // SAFETY: transaction monitor held; shutdown/stop before data retirement.
    unsafe {
        owner.metadata_control.cancel();
        owner.metadata_control.stop();
    }
    let worker = owner.storage().worker;
    // SAFETY: monitor/exclusive deallocation owns configuration during teardown.
    let lanes = unsafe { (*owner.metadata.get()).lanes };
    // SAFETY: stop closes admission and wakes waiters without claiming quiescence.
    unsafe { worker::stop(worker) };
    if lanes > 1 {
        // SAFETY: reader exists for a multi-lane configuration.
        unsafe { owner.cancel() };
    }
    // SAFETY: the child snapshot owns only child leases, never the primary.
    let family = unsafe { owner.family() };
    for child in family.children.iter() {
        // SAFETY: snapshot retains every child; stop/cancel ALL before join.
        unsafe {
            worker::stop((*child.reader).storage().worker);
            (*child.reader).cancel();
        }
    }
    for child in family.children.iter() {
        // SAFETY: the snapshot keeps every sibling alive; each child enters
        // its own monitor, which no caller of cleanup holds.
        unsafe { &*child.reader }.session().invalidate();
    }
    // SAFETY: no mutable membership borrow crosses releases or the executor fence.
    unsafe {
        owner.publish_children(Vec::new());
        worker::join(worker);
    }
    // SAFETY: all CPU borrowers are joined. Native clears the view and hands
    // back the RDMA owner it held, or null; the executor no longer serves a
    // session.
    let retiring = unsafe { (owner.native_io.take)(owner.native) };
    // SAFETY: the reader's live worker.
    unsafe { &*worker }.detach();
    // errno is kept across the teardown's diagnostics.
    let saved = errno();
    if !retiring.is_null() {
        // SAFETY: the unique owner creation returned, with no CPU borrower or
        // native alias left; failed destruction retains and fences the group
        // instead of freeing active storage.
        let result = resources::retire(unsafe { *Box::from_raw(retiring) });
        if result.error != 0 {
            let _ = writeln!(
                std::io::stderr(),
                "RDMA owner retained at stage {} (error {})",
                result.stage,
                result.error
            );
        }
    }
    // The queue pair is gone, so its link watch ends: a later loss of that
    // device's peer must not fence the lane's next queue pair.
    owner.unwatch_link();
    set_errno(saved);
    // SAFETY: the watch retires before the control socket; its source owns
    // the duplicated descriptor until its cancellation handler finishes. The
    // joined control allocation can then retire; later readiness observes no
    // connection.
    unsafe {
        owner.watch().stop();
        let control = (*owner.control.get()).take();
        drop(control);
    }
}
/// Retires a reader whose native initialization failed.
///
/// # Safety
/// `reader` is null or live, and no foreground operation runs.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReaderCleanup(reader: *mut Reader) {
    // SAFETY: the caller's contract.
    unsafe { cleanup(reader) };
}
/// Stops a mounted reader for good: a retained native owner closes admission
/// and I/O, independently of the reader's final destruction.
///
/// # Safety
/// `reader` is null or live, and its native owner retained through the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReaderInvalidate(reader: *mut Reader) {
    // SAFETY: the caller's contract; the session's monitor serializes
    // invalidation with foreground work.
    if let Some(reader) = unsafe { reader.as_ref() } {
        reader.session().invalidate();
    }
}
/// Destroys the reader from its native owner's dealloc: cleanup joins every
/// CPU user and retires or fences DMA before the core's allocations go, the
/// performance page among them.
///
/// # Safety
/// `reader` is null or uniquely owned, and no job escapes the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSReaderDestroyCore(reader: *mut Reader) {
    // SAFETY: the caller's contract.
    unsafe {
        cleanup(reader);
        reader_destroy(reader);
    }
}
