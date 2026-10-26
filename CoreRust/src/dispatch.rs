//! libdispatch, declared by hand as parallel.rs declares dispatch_apply_f:
//! serial queues with a QoS class, asynchronous, synchronous and delayed work,
//! read sources and groups. Work submitted here owns its context: a closure is
//! boxed into the call and dropped after it returns, and a source's context is
//! an Arc its finalizer releases once the source's last handler has returned.
use std::{
    ffi::{CStr, c_char, c_long, c_uint, c_void},
    ptr::{self, NonNull},
    sync::Arc,
};

type Function = unsafe extern "C" fn(*mut c_void);

/// libdispatch's read source type, which only its address names.
#[repr(C)]
struct SourceType {
    _opaque: [u8; 0],
}

unsafe extern "C" {
    static _dispatch_source_type_read: SourceType;
    fn dispatch_queue_create(label: *const c_char, attributes: *mut c_void) -> *mut c_void;
    fn dispatch_queue_attr_make_with_qos_class(
        attributes: *mut c_void,
        class: c_uint,
        priority: i32,
    ) -> *mut c_void;
    fn dispatch_queue_set_specific(
        queue: *mut c_void,
        key: *const c_void,
        context: *mut c_void,
        destructor: Option<Function>,
    );
    fn dispatch_get_specific(key: *const c_void) -> *mut c_void;
    fn dispatch_async_f(queue: *mut c_void, context: *mut c_void, work: Function);
    fn dispatch_sync_f(queue: *mut c_void, context: *mut c_void, work: Function);
    fn dispatch_after_f(when: u64, queue: *mut c_void, context: *mut c_void, work: Function);
    fn dispatch_time(when: u64, delta: i64) -> u64;
    fn dispatch_release(object: *mut c_void);
    fn dispatch_set_context(object: *mut c_void, context: *mut c_void);
    fn dispatch_set_finalizer_f(object: *mut c_void, finalizer: Function);
    fn dispatch_suspend(object: *mut c_void);
    fn dispatch_resume(object: *mut c_void);
    fn dispatch_source_create(
        kind: *const SourceType,
        handle: usize,
        mask: usize,
        queue: *mut c_void,
    ) -> *mut c_void;
    fn dispatch_source_set_event_handler_f(source: *mut c_void, handler: Function);
    fn dispatch_source_set_cancel_handler_f(source: *mut c_void, handler: Function);
    fn dispatch_source_cancel(source: *mut c_void);
    fn dispatch_group_create() -> *mut c_void;
    fn dispatch_group_async_f(
        group: *mut c_void,
        queue: *mut c_void,
        context: *mut c_void,
        work: Function,
    );
    fn dispatch_group_wait(group: *mut c_void, timeout: u64) -> c_long;
    fn dispatch_get_global_queue(identifier: isize, flags: usize) -> *mut c_void;
}

const NOW: u64 = 0;
const FOREVER: u64 = !0;

/// The QoS class of the work a person waits on, the class every read-path
/// executor and watch runs at.
pub(crate) const USER_INITIATED: c_uint = libc::qos_class_t::QOS_CLASS_USER_INITIATED as c_uint;
/// The QoS class of the link watcher's queue, above the lanes' own, so the
/// store that fences a lane is not queued behind the lane.
pub(crate) const USER_INTERACTIVE: c_uint = libc::qos_class_t::QOS_CLASS_USER_INTERACTIVE as c_uint;

/// A boxed closure's trampoline: the context is the box this call consumes.
unsafe extern "C" fn call(context: *mut c_void) {
    // SAFETY: Queue::call_after and Group::submit leaked exactly this box for
    // exactly one call.
    let work = unsafe { Box::from_raw(context.cast::<Box<dyn FnOnce() + Send>>()) };
    work();
}

unsafe extern "C" fn nothing(_: *mut c_void) {}

/// One serial queue, owned: the queue is released when this drops, after the
/// work still on it has run.
pub(crate) struct Queue(NonNull<c_void>);
// SAFETY: libdispatch queues are thread-safe objects; this owns one reference.
unsafe impl Send for Queue {}
// SAFETY: as above; every call here is safe from any thread.
unsafe impl Sync for Queue {}
impl Queue {
    /// A serial queue labeled `label`, at `class`, or at the default QoS
    /// without one.
    pub(crate) fn serial(label: &CStr, class: Option<c_uint>) -> Self {
        // SAFETY: a null serial attribute is valid input, and the attribute
        // the call returns is immortal.
        let attributes = class.map_or(ptr::null_mut(), |class| unsafe {
            dispatch_queue_attr_make_with_qos_class(ptr::null_mut(), class, 0)
        });
        // SAFETY: libdispatch copies the terminated label.
        let queue = unsafe { dispatch_queue_create(label.as_ptr(), attributes) };
        Self(NonNull::new(queue).expect("libdispatch created the queue"))
    }
    pub(crate) fn raw(&self) -> *mut c_void {
        self.0.as_ptr()
    }
    /// Marks this queue with `value` under `key`, for `is_current`.
    pub(crate) fn set_specific(&self, key: *const u8, value: *const c_void) {
        // SAFETY: the key is a static's address and the value a plain word;
        // without a destructor libdispatch never dereferences either.
        unsafe { dispatch_queue_set_specific(self.raw(), key.cast(), value.cast_mut(), None) };
    }
    /// Whether the calling code runs on the queue `set_specific` marked with
    /// this nonnull `value` under `key`.
    pub(crate) fn is_current(key: *const u8, value: *const c_void) -> bool {
        // SAFETY: a lookup by the static key's address.
        let current = unsafe { dispatch_get_specific(key.cast()) };
        current == value.cast_mut()
    }
    /// Submits `work(context)` asynchronously.
    ///
    /// # Safety
    /// `work` must take ownership of whatever `context` holds and keep it
    /// valid through its return.
    pub(crate) unsafe fn submit(&self, context: *mut c_void, work: Function) {
        // SAFETY: the caller's contract for the context.
        unsafe { dispatch_async_f(self.raw(), context, work) };
    }
    /// Submits `work(context)` once `delay` nanoseconds have passed.
    ///
    /// # Safety
    /// As for `submit`.
    pub(crate) unsafe fn submit_after(&self, delay: u64, context: *mut c_void, work: Function) {
        // SAFETY: a relative time from now; the caller's contract for the context.
        unsafe {
            dispatch_after_f(
                dispatch_time(NOW, delay.min(i64::MAX as u64) as i64),
                self.raw(),
                context,
                work,
            )
        };
    }
    /// Returns once all work submitted to this queue before the call has run.
    /// The caller must not be running on this queue.
    pub(crate) fn fence(&self) {
        // SAFETY: an empty work item with no context.
        unsafe { dispatch_sync_f(self.raw(), ptr::null_mut(), nothing) };
    }
    /// Runs `work` on this queue once `seconds` have passed.
    pub(crate) fn call_after(&self, seconds: f64, work: impl FnOnce() + Send + 'static) {
        let work: Box<Box<dyn FnOnce() + Send>> = Box::new(Box::new(work));
        // SAFETY: a relative time from now; `call` consumes the box once.
        unsafe {
            dispatch_after_f(
                dispatch_time(NOW, (seconds * 1e9) as i64),
                self.raw(),
                Box::into_raw(work).cast(),
                call,
            )
        };
    }
}
impl Drop for Queue {
    fn drop(&mut self) {
        // SAFETY: the reference this owner holds; queued work retains the queue.
        unsafe { dispatch_release(self.raw()) };
    }
}

/// Submits `work(context)` to libdispatch's global queue of `class`, which
/// sets up no autorelease pool of its own.
///
/// # Safety
/// `work` must take ownership of whatever `context` holds and keep it valid
/// through its return.
pub(crate) unsafe fn submit_global(class: c_uint, context: *mut c_void, work: Function) {
    // SAFETY: the global queue is immortal; the caller's contract for the context.
    unsafe { dispatch_async_f(dispatch_get_global_queue(class as isize, 0), context, work) };
}

/// Runs `work` on libdispatch's global queue of `class`, inside an
/// autorelease pool.
pub(crate) fn call_global(class: c_uint, work: impl FnOnce() + Send + 'static) {
    let work: Box<Box<dyn FnOnce() + Send>> = Box::new(Box::new(move || {
        let _pool = crate::native::Pool::push();
        work();
    }));
    // SAFETY: `call` consumes the box once.
    unsafe { submit_global(class, Box::into_raw(work).cast(), call) };
}

/// What a read source runs: `event` when its descriptor is readable and
/// `cancel` once after cancellation, each given the context the source holds.
pub(crate) struct Handlers<C> {
    pub(crate) context: Arc<C>,
    pub(crate) event: Function,
    pub(crate) cancel: Function,
}

unsafe extern "C" fn finalize<C>(context: *mut c_void) {
    // SAFETY: Source::read stored this one reference as the context; the
    // finalizer runs once, after the source's last handler has returned.
    drop(unsafe { Arc::from_raw(context.cast_const().cast::<C>()) });
}

/// One read source, owned. libdispatch creates it inactive: the owner
/// activates it with `resume`, and must balance every `suspend` and cancel it
/// before dropping it, as libdispatch requires of a released source.
pub(crate) struct Source(NonNull<c_void>);
// SAFETY: libdispatch sources are thread-safe objects; this owns one reference.
unsafe impl Send for Source {}
impl Source {
    /// A read source on `descriptor`, delivered on `queue`, or None. The
    /// handlers take the context through the source's life; the descriptor
    /// stays the caller's to close.
    pub(crate) fn read<C>(descriptor: i32, queue: &Queue, handlers: Handlers<C>) -> Option<Self> {
        // SAFETY: the static type's address and a live queue.
        let source = unsafe {
            dispatch_source_create(
                &raw const _dispatch_source_type_read,
                descriptor as usize,
                0,
                queue.raw(),
            )
        };
        let source = NonNull::new(source)?;
        // SAFETY: an inactive source: nothing runs until resume. The context
        // reference passes to the finalizer, which every source runs.
        unsafe {
            dispatch_set_context(
                source.as_ptr(),
                Arc::into_raw(handlers.context).cast_mut().cast(),
            );
            dispatch_set_finalizer_f(source.as_ptr(), finalize::<C>);
            dispatch_source_set_event_handler_f(source.as_ptr(), handlers.event);
            dispatch_source_set_cancel_handler_f(source.as_ptr(), handlers.cancel);
        }
        Some(Self(source))
    }
    pub(crate) fn suspend(&self) {
        // SAFETY: a live source; its owner balances suspension.
        unsafe { dispatch_suspend(self.0.as_ptr()) };
    }
    pub(crate) fn resume(&self) {
        // SAFETY: a live source suspended or never activated, per its owner.
        unsafe { dispatch_resume(self.0.as_ptr()) };
    }
    pub(crate) fn cancel(&self) {
        // SAFETY: a live source; an event handler already running finishes,
        // and the cancel handler runs after it.
        unsafe { dispatch_source_cancel(self.0.as_ptr()) };
    }
}
impl Drop for Source {
    fn drop(&mut self) {
        // SAFETY: the owner's reference to a cancelled, balanced source.
        unsafe { dispatch_release(self.0.as_ptr()) };
    }
}

/// A group of jobs on libdispatch's global queue at a QoS class, each in its
/// own autorelease pool, which `wait` joins.
pub(crate) struct Group(NonNull<c_void>);
impl Group {
    pub(crate) fn new() -> Self {
        // SAFETY: a plain constructor.
        Self(
            NonNull::new(unsafe { dispatch_group_create() })
                .expect("libdispatch created the group"),
        )
    }
    /// Runs `work` on the global queue of `class`, inside an autorelease pool.
    pub(crate) fn submit(&self, class: c_uint, work: impl FnOnce() + Send + 'static) {
        let work: Box<Box<dyn FnOnce() + Send>> = Box::new(Box::new(move || {
            let _pool = crate::native::Pool::push();
            work();
        }));
        // SAFETY: the global queue is immortal; `call` consumes the box once.
        unsafe {
            dispatch_group_async_f(
                self.0.as_ptr(),
                dispatch_get_global_queue(class as isize, 0),
                Box::into_raw(work).cast(),
                call,
            )
        };
    }
    /// Returns once every submitted job has returned.
    pub(crate) fn wait(&self) {
        // SAFETY: a live group; waiting forever cannot time out.
        unsafe { dispatch_group_wait(self.0.as_ptr(), FOREVER) };
    }
}
impl Drop for Group {
    fn drop(&mut self) {
        // SAFETY: the owner's reference; submitted jobs retain the group.
        unsafe { dispatch_release(self.0.as_ptr()) };
    }
}

#[cfg(test)]
#[path = "dispatch_tests.rs"]
mod tests;
