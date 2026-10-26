//! The reader's native owner, an Objective-C object, across the work the core
//! submits to libdispatch. A stream job holds the owner strongly from its
//! submission through its return, and a watch event or the resume poll loads
//! it from a weak reference and holds it through the call, as an Objective-C
//! block's strong and __weak captures do. The owner destroys the reader core
//! from its dealloc, so a held owner keeps the core alive; a null owner, which
//! only the library's tests use, is never retained or loaded. The volume holds
//! FSKit's objects, its items, records, buffers and replies, as plain object
//! leases, and reads a read buffer's bytes through the one message it sends.
use std::{
    cell::UnsafeCell,
    ffi::{c_char, c_void},
    ptr,
    sync::atomic::{AtomicPtr, Ordering},
};

#[link(name = "objc")]
unsafe extern "C" {
    fn objc_retain(object: *mut c_void) -> *mut c_void;
    fn objc_release(object: *mut c_void);
    /// Sent only as -[FSMutableFileDataBuffer mutableBytes], whose signature
    /// this declaration is.
    fn objc_msgSend(receiver: *mut c_void, selector: *const c_void) -> *mut c_void;
    fn sel_registerName(name: *const c_char) -> *const c_void;
    fn objc_initWeak(location: *mut *mut c_void, object: *mut c_void) -> *mut c_void;
    fn objc_loadWeakRetained(location: *mut *mut c_void) -> *mut c_void;
    fn objc_destroyWeak(location: *mut *mut c_void);
    fn objc_autoreleasePoolPush() -> *mut c_void;
    fn objc_autoreleasePoolPop(pool: *mut c_void);
}

/// Takes a new reference to `object`.
///
/// # Safety
/// `object` is a live Objective-C object.
pub(crate) unsafe fn retain(object: *mut c_void) {
    // SAFETY: the caller's live object.
    unsafe { objc_retain(object) };
}
/// Releases one reference to `object`, as an object lease's release.
///
/// # Safety
/// The caller owns the reference it gives up.
pub(crate) unsafe extern "C" fn release(object: *mut c_void) {
    // SAFETY: the caller's reference.
    unsafe { objc_release(object) };
}
/// The selector of -[FSMutableFileDataBuffer mutableBytes], registered once.
static MUTABLE_BYTES: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
/// The writable bytes of an FSKit read buffer, which stay valid while the
/// buffer lives. The property is unavailable to Swift, so Rust sends it.
///
/// # Safety
/// `buffer` is a live FSMutableFileDataBuffer.
pub(crate) unsafe fn mutable_bytes(buffer: *mut c_void) -> *mut u8 {
    let mut selector = MUTABLE_BYTES.load(Ordering::Relaxed);
    if selector.is_null() {
        // SAFETY: a terminated selector name; registration is idempotent.
        selector = unsafe { sel_registerName(c"mutableBytes".as_ptr()) }.cast_mut();
        MUTABLE_BYTES.store(selector, Ordering::Relaxed);
    }
    // SAFETY: the caller's live buffer answers this selector with its bytes.
    unsafe { objc_msgSend(buffer, selector) }.cast()
}

/// One strong reference to the owner, released on drop. Releasing the last
/// one runs the owner's dealloc on the dropping thread.
pub(crate) struct Strong(*mut c_void);
// SAFETY: Objective-C retain counts are thread-safe; the reference may be
// released on any thread.
unsafe impl Send for Strong {}
impl Strong {
    /// Takes a new strong reference to `owner`, a live object or null.
    ///
    /// # Safety
    /// A nonnull owner is a live Objective-C object.
    pub(crate) unsafe fn retain(owner: *mut c_void) -> Self {
        if !owner.is_null() {
            // SAFETY: the caller's live object.
            unsafe { objc_retain(owner) };
        }
        Self(owner)
    }
    /// Adopts a strong reference `retain` took and its holder forgot.
    ///
    /// # Safety
    /// Exactly one forgotten reference to `owner`, or null.
    pub(crate) unsafe fn adopt(owner: *mut c_void) -> Self {
        Self(owner)
    }
}
impl Drop for Strong {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: balances the reference this value holds.
            unsafe { objc_release(self.0) };
        }
    }
}

/// A weak reference to the owner. It never keeps the owner alive, and stops
/// loading once the owner's dealloc has begun.
pub(crate) struct Weak(Box<UnsafeCell<*mut c_void>>);
// SAFETY: the runtime's weak functions are thread-safe on a slot that stays
// at one address, which the box provides.
unsafe impl Send for Weak {}
// SAFETY: as above; load and drop are the only operations.
unsafe impl Sync for Weak {}
impl Weak {
    /// # Safety
    /// A nonnull owner is a live Objective-C object that allows weak references.
    pub(crate) unsafe fn new(owner: *mut c_void) -> Self {
        let slot = Box::new(UnsafeCell::new(ptr::null_mut()));
        // SAFETY: a fresh slot at a stable address, and the caller's object.
        unsafe { objc_initWeak(slot.get(), owner) };
        Self(slot)
    }
    /// A strong reference to the owner, or None once its dealloc has begun.
    pub(crate) fn load(&self) -> Option<Strong> {
        // SAFETY: a slot objc_initWeak initialized and only these calls touch.
        let owner = unsafe { objc_loadWeakRetained(self.0.get()) };
        (!owner.is_null()).then_some(Strong(owner))
    }
}
impl Drop for Weak {
    fn drop(&mut self) {
        // SAFETY: the slot objc_initWeak initialized, destroyed once.
        unsafe { objc_destroyWeak(self.0.get()) };
    }
}

/// An autorelease pool around a job on libdispatch's global queue, which sets
/// up none of its own: objects the job's native callbacks autorelease are
/// released when it drops.
pub(crate) struct Pool(*mut c_void);
impl Pool {
    pub(crate) fn push() -> Self {
        // SAFETY: pushes a pool on this thread, popped by drop on this thread.
        Self(unsafe { objc_autoreleasePoolPush() })
    }
}
impl Drop for Pool {
    fn drop(&mut self) {
        // SAFETY: the pool push returned, popped on the pushing thread.
        unsafe { objc_autoreleasePoolPop(self.0) };
    }
}
