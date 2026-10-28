//! Relay transport only. Swift owns broker policy; the caller retains this
//! handle until both pump calls finish, including after cancellation. Rust
//! moves the bytes of the relay's local socket itself, which it makes
//! non-blocking and gives larger buffers (control.rs): the upload waits for
//! bytes in poll(2), never in read(2), whose wake macOS can lose, and the
//! download waits for room in poll(2) too, and sends with MSG_NOSIGNAL, never
//! raising SIGPIPE.

use crate::control::{Wait, enlarge_buffers, monotonic, receive, set_nonblocking, transmit};
use rustix::net::Shutdown;
use std::{
    ffi::{c_int, c_void},
    os::fd::{AsFd, FromRawFd, OwnedFd},
    ptr, slice,
    sync::atomic::{AtomicBool, Ordering},
};
type Consume = unsafe extern "C" fn(*mut c_void, *const c_void, usize) -> bool;
/// The most an upload reads from the local socket at once.
const CHUNK: usize = 64 * 1024;
/// How long a pump waits in poll(2) at a time, the upload for bytes and the
/// download for room, before it checks again whether the relay has stopped.
/// poll has not been seen to lose a wake, but one lost at the relay's
/// shutdown would hold the pump, and every later one on its broker's serial
/// queue, until the Agent restarted: the check ends it within this many
/// seconds of the cancel instead.
const SLICE_SECONDS: f64 = 1.0;
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Io {
    write: unsafe extern "C" fn(*mut c_void, *const c_void, usize) -> bool,
    read: unsafe extern "C" fn(*mut c_void, *mut c_void, Consume) -> c_int,
    pub(crate) cancel: unsafe extern "C" fn(*mut c_void),
    pub(crate) release: unsafe extern "C" fn(*mut c_void),
}

core_layout! {
    RotorFSRelayIO(Io): size 32, align 8 {
        writeRemote = write: 0,
        readRemote = read: 8,
        cancelRemote = cancel: 16,
        releaseRemote = release: 24,
    }
}

struct Remote {
    pointer: *mut c_void,
    io: Io,
}
impl Drop for Remote {
    fn drop(&mut self) {
        // SAFETY: this is the final owner of the native retained reference.
        unsafe { (self.io.release)(self.pointer) }
    }
}
pub struct Relay {
    fd: OwnedFd,
    remote: Remote,
    stopped: AtomicBool,
}
impl Relay {
    fn stop(&self) {
        if self.stopped.swap(true, Ordering::AcqRel) {
            return;
        }
        // The shutdown ends either pump waiting in poll, and keeps the
        // descriptor until destroy. Its result is ignored: the relay stops
        // either way.
        let _ = rustix::net::shutdown(&self.fd, Shutdown::Both);
        // SAFETY: retained self keeps the remote alive. No state lock is held
        // across native cancellation, which may release a blocked pump.
        unsafe { (self.remote.io.cancel)(self.remote.pointer) };
    }
    fn stopped(&self) -> bool {
        self.stopped.load(Ordering::Acquire)
    }
    fn write_local(&self, bytes: *const c_void, length: usize) -> bool {
        if bytes.is_null() || length == 0 || length > isize::MAX as usize {
            return false;
        }
        // SAFETY: synchronous native read callback lends this full immutable
        // allocation through this call; the sends only read it.
        let bytes = unsafe { slice::from_raw_parts(bytes.cast::<u8>(), length) };
        let mut done = 0;
        // The last send filled the socket, so the next one waits in poll
        // first (control::transmit).
        let mut full = false;
        while done < length && !self.stopped() {
            // The relay has no deadline: only room, the relay's own shutdown,
            // the peer's close or an error ends a wait for room. A slice that
            // ends with none of them checks whether the relay has stopped and
            // waits again, as the upload does. A peer that closed is EPIPE,
            // never SIGPIPE.
            let slice = Wait::Until(monotonic() + SLICE_SECONDS);
            let count = match transmit(self.fd.as_fd(), &bytes[done..], slice, full) {
                Ok(count) => count,
                Err(libc::ETIMEDOUT) => {
                    full = true;
                    continue;
                }
                Err(_) => return false,
            };
            if count == 0 || count > length - done {
                return false;
            }
            full = count < length - done;
            done += count;
        }
        done == length
    }
}
impl Drop for Relay {
    fn drop(&mut self) {
        self.stop();
    }
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSRelayCreate(
    fd: c_int,
    remote: *mut c_void,
    io: *const Io,
) -> *mut Relay {
    if fd < 0 || remote.is_null() || io.is_null() {
        return ptr::null_mut();
    }
    // SAFETY: success consumes the caller's exclusively owned descriptor.
    let fd = unsafe { OwnedFd::from_raw_fd(fd) };
    // The pumps then wait only in poll(2) slices that see the relay stop. A
    // descriptor that refuses the flag keeps blocking sends, which the relay's
    // shutdown wakes too, rather than fail a create the Agent counts on.
    let _ = set_nonblocking(fd.as_fd());
    // Larger buffers each way, the twin of the broker client's (control.rs):
    // the Agent's send buffer paces the download. A size the kernel refuses
    // keeps its default, never a failed create, as a refused flag does.
    enlarge_buffers(fd.as_fd());
    Box::into_raw(Box::new(Relay {
        fd,
        remote: Remote {
            pointer: remote,
            // SAFETY: caller supplies a readable table with lifetime-stable callbacks.
            io: unsafe { *io },
        },
        stopped: AtomicBool::new(false),
    }))
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSRelayCancel(relay: *const Relay) {
    // SAFETY: caller retains the relay through cancellation and outstanding pumps.
    unsafe { &*relay }.stop();
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSRelayDestroy(relay: *mut Relay) {
    if !relay.is_null() {
        // SAFETY: consume the unique handle only after both pump calls return.
        drop(unsafe { Box::from_raw(relay) });
    }
}
unsafe extern "C" fn consume(context: *mut c_void, bytes: *const c_void, length: usize) -> bool {
    // SAFETY: native read invokes synchronously with this live borrowed relay;
    // bytes covers length immutable readable bytes through write_local return.
    unsafe { &*context.cast::<Relay>() }.write_local(bytes, length)
}
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RotorFSRelayPump(relay: *const Relay, upload: bool) {
    // SAFETY: caller retains this immutable relay until both pump calls return.
    let relay = unsafe { &*relay };
    if upload {
        let mut bytes = vec![0_u8; CHUNK];
        while !relay.stopped() {
            let fd = relay.fd.as_fd();
            // The relay has no deadline: only bytes, the end of the stream or
            // an error end the upload, so the relay's own shutdown, the peer's
            // shutdown or its close. A slice that ends with none of them
            // checks whether the relay has stopped and waits again, so a lost
            // wake cannot hold the upload past its cancel. Each read tries
            // recv first, even after a short one: the remote write between
            // them gives the peer time to send more.
            let slice = Wait::Until(monotonic() + SLICE_SECONDS);
            // SAFETY: the read borrows one exclusive pump buffer.
            let received = unsafe { receive(fd, bytes.as_mut_ptr(), bytes.len(), slice, false) };
            let count = match received {
                Ok(count) if count > 0 && count <= bytes.len() => count,
                Err(libc::ETIMEDOUT) => continue,
                _ => break,
            };
            // SAFETY: native TLS copies/consumes this immutable chunk before return.
            if !unsafe {
                (relay.remote.io.write)(relay.remote.pointer, bytes.as_ptr().cast(), count)
            } {
                break;
            }
        }
    } else {
        while !relay.stopped() {
            // SAFETY: relay, context and callback remain live through synchronous
            // native read/consume. Native Data is never retained or copied by Rust.
            if unsafe {
                (relay.remote.io.read)(
                    relay.remote.pointer,
                    (relay as *const Relay).cast_mut().cast(),
                    consume,
                )
            } != 1
            {
                break;
            }
        }
    }
}

#[cfg(test)]
#[path = "relay_tests.rs"]
mod tests;
