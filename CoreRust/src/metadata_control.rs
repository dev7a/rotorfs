//! One metadata-only sibling of an authenticated data family. No stream, cache,
//! registered memory or QP lives here. Its recursive monitor protects complete
//! transactions. The lock order is the reader's monitor, then this one, then
//! an auxiliary lane's monitor, which cleanup takes inside this one to
//! invalidate the lane; nothing that holds a lane's monitor takes its
//! primary's metadata monitor.
use crate::{
    control::Control,
    reader::Reader,
    watch::{Condition, Watch},
};
use std::{
    ffi::c_int,
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
};

/// A monitor its holder may enter again: cleanup and a resume's rebind run
/// whole metadata transactions, and their own teardown, inside one. A thread
/// is named by its pthread, which is unique among live threads.
struct Monitor {
    /// The holder and how many times it has entered; no holder at depth zero.
    holder: Mutex<(usize, usize)>,
    released: Condvar,
}
pub(crate) struct Guard<'a>(&'a Monitor);
impl Drop for Guard<'_> {
    fn drop(&mut self) {
        let mut holder = self.0.holder.lock().expect("monitor poisoned");
        holder.1 -= 1;
        if holder.1 == 0 {
            holder.0 = 0;
            self.0.released.notify_one();
        }
    }
}
impl Monitor {
    fn enter(&self) -> Guard<'_> {
        // SAFETY: a plain query of the calling thread.
        let thread = unsafe { libc::pthread_self() } as usize;
        let mut holder = self.holder.lock().expect("monitor poisoned");
        while holder.1 != 0 && holder.0 != thread {
            holder = self.released.wait(holder).expect("monitor poisoned");
        }
        *holder = (thread, holder.1 + 1);
        Guard(self)
    }
}

pub(crate) struct Channel {
    monitor: Monitor,
    control: Mutex<Option<Arc<Control>>>,
    pub(crate) watch: Watch,
    attached: AtomicBool,
    binding: AtomicU64,
    next: AtomicU64,
}
impl Channel {
    pub(crate) fn new() -> Self {
        Self {
            monitor: Monitor {
                holder: Mutex::new((0, 0)),
                released: Condvar::new(),
            },
            control: Mutex::new(None),
            watch: Watch::new(
                Arc::new(Condition::new()),
                c"com.dev7a.RotorFS.metadata-control-watch",
            ),
            attached: AtomicBool::new(false),
            binding: AtomicU64::new(0),
            next: AtomicU64::new(1),
        }
    }
    pub(crate) fn monitor(&self) -> Guard<'_> {
        self.monitor.enter()
    }
    pub(crate) fn attached(&self) -> bool {
        self.attached.load(Ordering::Acquire)
    }
    pub(crate) fn binding(&self) -> u64 {
        self.binding.load(Ordering::Acquire)
    }
    pub(crate) fn next(&self) -> u64 {
        self.next.fetch_add(1, Ordering::Relaxed)
    }
    pub(crate) unsafe fn control(&self) -> Option<Arc<Control>> {
        // Short owned lease permits cancellation without the transaction monitor.
        self.control.lock().unwrap().clone()
    }
    pub(crate) unsafe fn install(&self, control: Box<Control>) {
        // SAFETY: primary and metadata monitors held; old sibling is retired.
        let old = self.control.lock().unwrap().replace(Arc::from(control));
        drop(old);
        self.next.store(1, Ordering::Relaxed);
        self.attached.store(true, Ordering::Release);
    }
    pub(crate) fn pending(&self, value: bool) {
        self.watch.pending(value);
    }
    pub(crate) unsafe fn stop(&self) {
        let _guard = self.monitor();
        self.attached.store(false, Ordering::Release);
        self.binding.fetch_add(1, Ordering::AcqRel);
        // SAFETY: transaction monitor excludes every control borrower. Stop
        // balances source suspension before dropping the original descriptor.
        unsafe { self.watch.stop() };
        self.pending(false);
        let old = self.control.lock().unwrap().take();
        drop(old);
    }
    pub(crate) unsafe fn cancel(&self) {
        // SAFETY: a short Arc lease keeps control live without the transaction
        // monitor, so shutdown can end a transaction waiting for its response,
        // which it does in poll(2), never in read(2) (control.rs).
        if let Some(control) = unsafe { self.control() } {
            control.cancel();
        }
    }
}

/// Fault publication happens under the metadata monitor, but retirement never
/// acquires primary in that scope. A delayed event cannot poison a new binding.
pub(crate) unsafe fn finish_failure(reader: &Reader, binding: u64) {
    // Failure was published before checking this condition-protected count. A
    // final family release either sees it, or has already removed its last
    // lease and this path performs cleanup. Never wait on live data DMA here.
    if reader.watch().has_demands() {
        return;
    }
    let _primary = reader.session().monitor();
    let _metadata = reader.metadata_control.monitor();
    if reader.metadata_control.binding() == binding {
        // Primary→metadata excludes replacement and all metadata borrows;
        // existing demand leases still defer data-resource retirement.
        reader.session().terminal_locked();
    }
}

/// An event on the metadata control duplicate `descriptor`.
///
/// # Safety
/// The event's handler holds the native owner, and so the reader, through
/// return; its source keeps the duplicate open.
pub(crate) unsafe fn readable(reader: &Reader, descriptor: c_int) {
    let (failed, binding) = {
        let _guard = reader.metadata_control.monitor();
        // SAFETY: metadata monitor protects source/control identity; this only
        // publishes atomic failure and never acquires the primary monitor.
        (
            unsafe {
                reader
                    .metadata_control
                    .watch
                    .readable_deferred(reader.session(), descriptor)
            },
            reader.metadata_control.binding(),
        )
    };
    if failed {
        // SAFETY: metadata guard ended; the event holds the native owner.
        unsafe { finish_failure(reader, binding) };
    }
}
