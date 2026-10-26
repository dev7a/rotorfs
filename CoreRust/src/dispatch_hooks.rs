//! The executors and read sources the library's tests see. This test binary
//! defines dispatch_async_f, dispatch_source_create, dispatch_suspend,
//! dispatch_resume and dispatch_source_cancel, so the static linker binds
//! every call in it to these definitions. Each forwards to libdispatch's
//! through dlsym(RTLD_NEXT); a test that holds a queue sees more: work
//! submitted to it asynchronously is kept for the test to run or drop instead
//! of being queued, and every read source created on it is recorded with its
//! suspensions, still activated, suspended and cancelled for real, or fails
//! to be created when the test asks. Queues no test holds, which every other
//! test uses, are untouched.
use std::{
    ffi::{CStr, c_int, c_void},
    sync::{
        Mutex,
        atomic::{AtomicPtr, Ordering},
    },
};

type Function = unsafe extern "C" fn(*mut c_void);

/// One read source created on a held queue.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Source {
    pub(crate) source: usize,
    pub(crate) descriptor: c_int,
    /// Suspensions not yet resumed, counting creation's inactive state.
    pub(crate) suspended: i32,
    pub(crate) suspends: u32,
    pub(crate) resumes: u32,
    pub(crate) cancelled: bool,
    /// Whether the record still counts its source's effects: a later source
    /// that takes the same address ends it, so the record keeps the released
    /// source's final counts.
    live: bool,
}
struct Held {
    queue: usize,
    work: Vec<(usize, Function)>,
    sources: Vec<Source>,
    fail_creation: bool,
}
static HELD: Mutex<Vec<Held>> = Mutex::new(Vec::new());

fn held<R>(call: impl FnOnce(&mut Vec<Held>) -> R) -> R {
    call(&mut HELD.lock().unwrap_or_else(|e| e.into_inner()))
}

/// A queue a test holds until this drops. Work it kept and never ran or
/// dropped is leaked with it.
#[must_use]
pub(crate) struct Hold(usize);
impl Drop for Hold {
    fn drop(&mut self) {
        held(|queues| queues.retain(|q| q.queue != self.0));
    }
}
/// Holds `queue`: its asynchronous work and its read sources are this test's.
pub(crate) fn hold(queue: *mut c_void) -> Hold {
    held(|queues| {
        queues.push(Held {
            queue: queue as usize,
            work: Vec::new(),
            sources: Vec::new(),
            fail_creation: false,
        })
    });
    Hold(queue as usize)
}
impl Hold {
    /// The work kept so far, oldest first, removed from the queue's record:
    /// each is a context and the function that owns it.
    pub(crate) fn take_work(&self) -> Vec<(*mut c_void, Function)> {
        held(|queues| {
            let queue = queues.iter_mut().find(|q| q.queue == self.0).unwrap();
            queue
                .work
                .drain(..)
                .map(|(context, work)| (context as *mut c_void, work))
                .collect()
        })
    }
    /// How much work is kept.
    pub(crate) fn pending(&self) -> usize {
        held(|queues| {
            queues
                .iter()
                .find(|q| q.queue == self.0)
                .unwrap()
                .work
                .len()
        })
    }
    /// The read sources created on the queue, oldest first.
    pub(crate) fn sources(&self) -> Vec<Source> {
        held(|queues| {
            queues
                .iter()
                .find(|q| q.queue == self.0)
                .unwrap()
                .sources
                .clone()
        })
    }
    /// Makes source creation on the queue fail, or succeed again.
    pub(crate) fn fail_creation(&self, fail: bool) {
        held(|queues| {
            queues
                .iter_mut()
                .find(|q| q.queue == self.0)
                .unwrap()
                .fail_creation = fail
        });
    }
}
fn record(source: *mut c_void, change: impl FnOnce(&mut Source)) {
    held(|queues| {
        if let Some(record) = queues
            .iter_mut()
            .flat_map(|q| q.sources.iter_mut())
            .find(|s| s.live && s.source == source as usize)
        {
            change(record);
        }
    });
}

/// libdispatch's definition of `name`, looked up once into `cache`. A race
/// only stores the same pointer twice.
fn system(cache: &AtomicPtr<c_void>, name: &CStr) -> *mut c_void {
    let mut function = cache.load(Ordering::Relaxed);
    if function.is_null() {
        // SAFETY: a terminated symbol name; RTLD_NEXT searches the images
        // loaded after this one, where libdispatch defines it.
        function = unsafe { libc::dlsym(libc::RTLD_NEXT, name.as_ptr()) };
        assert!(!function.is_null(), "{name:?} is not in libdispatch");
        cache.store(function, Ordering::Relaxed);
    }
    function
}

/// libdispatch's dispatch_async_f, or a held queue's keeping.
///
/// # Safety
/// dispatch_async_f's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn dispatch_async_f(queue: *mut c_void, context: *mut c_void, work: Function) {
    let kept = held(|queues| {
        queues
            .iter_mut()
            .find(|q| q.queue == queue as usize)
            .map(|q| q.work.push((context as usize, work)))
            .is_some()
    });
    if kept {
        return;
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    // SAFETY: libdispatch's dispatch_async_f has this signature.
    let real: unsafe extern "C" fn(*mut c_void, *mut c_void, Function) =
        unsafe { std::mem::transmute(system(&REAL, c"dispatch_async_f")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    unsafe { real(queue, context, work) }
}
/// libdispatch's dispatch_source_create, recorded or failed on a held queue.
///
/// # Safety
/// dispatch_source_create's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn dispatch_source_create(
    kind: *const c_void,
    handle: usize,
    mask: usize,
    queue: *mut c_void,
) -> *mut c_void {
    if held(|queues| {
        queues
            .iter()
            .any(|q| q.queue == queue as usize && q.fail_creation)
    }) {
        return std::ptr::null_mut();
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    // SAFETY: libdispatch's dispatch_source_create has this signature.
    let real: unsafe extern "C" fn(*const c_void, usize, usize, *mut c_void) -> *mut c_void =
        unsafe { std::mem::transmute(system(&REAL, c"dispatch_source_create")) };
    // SAFETY: the caller's arguments, forwarded unchanged.
    let source = unsafe { real(kind, handle, mask, queue) };
    if !source.is_null() {
        held(|queues| {
            // A new source may take a released one's address: no record of
            // that one may count this one's effects.
            for record in queues.iter_mut().flat_map(|q| q.sources.iter_mut()) {
                if record.source == source as usize {
                    record.live = false;
                }
            }
            if let Some(q) = queues.iter_mut().find(|q| q.queue == queue as usize) {
                q.sources.push(Source {
                    source: source as usize,
                    descriptor: handle as c_int,
                    suspended: 1,
                    suspends: 0,
                    resumes: 0,
                    cancelled: false,
                    live: true,
                });
            }
        });
    }
    source
}
/// libdispatch's dispatch_suspend, counted for a recorded source.
///
/// # Safety
/// dispatch_suspend's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn dispatch_suspend(object: *mut c_void) {
    record(object, |s| {
        s.suspended += 1;
        s.suspends += 1;
    });
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    // SAFETY: libdispatch's dispatch_suspend has this signature.
    let real: unsafe extern "C" fn(*mut c_void) =
        unsafe { std::mem::transmute(system(&REAL, c"dispatch_suspend")) };
    // SAFETY: the caller's argument, forwarded unchanged.
    unsafe { real(object) }
}
/// libdispatch's dispatch_resume, counted for a recorded source.
///
/// # Safety
/// dispatch_resume's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn dispatch_resume(object: *mut c_void) {
    record(object, |s| {
        s.suspended -= 1;
        s.resumes += 1;
    });
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    // SAFETY: libdispatch's dispatch_resume has this signature.
    let real: unsafe extern "C" fn(*mut c_void) =
        unsafe { std::mem::transmute(system(&REAL, c"dispatch_resume")) };
    // SAFETY: the caller's argument, forwarded unchanged.
    unsafe { real(object) }
}
/// libdispatch's dispatch_source_cancel, recorded for a recorded source.
///
/// # Safety
/// dispatch_source_cancel's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn dispatch_source_cancel(source: *mut c_void) {
    record(source, |s| {
        assert!(!s.cancelled, "a source is cancelled once");
        s.cancelled = true;
    });
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(std::ptr::null_mut());
    // SAFETY: libdispatch's dispatch_source_cancel has this signature.
    let real: unsafe extern "C" fn(*mut c_void) =
        unsafe { std::mem::transmute(system(&REAL, c"dispatch_source_cancel")) };
    // SAFETY: the caller's argument, forwarded unchanged.
    unsafe { real(source) }
}
