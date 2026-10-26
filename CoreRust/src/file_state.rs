//! Owned native object leases used by filesystem and transport engines.
//! The owning component supplies synchronization and a non-reentrant release.
use std::ffi::c_void;

pub(crate) struct Object {
    pub(crate) pointer: *mut c_void,
    pub(crate) release: unsafe extern "C" fn(*mut c_void),
}
impl Drop for Object {
    fn drop(&mut self) {
        // SAFETY: balances exactly this object's retain, without owner reentry.
        unsafe { (self.release)(self.pointer) };
    }
}
