//! One lane's client uplink: the sequence its frames carry and the idle clock
//! that decides when a frame rings the server's doorbell first. The lane's CQ
//! owner is the only sender.
use crate::{protocol, response::transfer_request, verbs};
use std::{
    ffi::c_int,
    sync::atomic::{AtomicU64, Ordering::Relaxed},
};

const FRAME: usize = protocol::TLShareControlFrameBytes as usize;
const DOORBELL: f64 = protocol::TLShareUplinkDoorbellMilliseconds as f64 / 1000.;

/// Relaxed atomics: one lane's CQ has a single owner at a time, and the stream
/// worker, direct batches, writes and metadata hand it over through joins.
pub(crate) struct Lane {
    /// The sequence the next frame carries: 1 after each proof.
    sequence: AtomicU64,
    /// f64 bits of the clock read just before the lane's last SEND post.
    active: AtomicU64,
}
impl Default for Lane {
    fn default() -> Self {
        Self {
            sequence: AtomicU64::new(1),
            active: AtomicU64::new(0),
        }
    }
}
impl Lane {
    /// A new proof starts a new uplink. The first step after it always rings:
    /// no SEND of this lane bounds when the server went idle.
    pub(crate) fn reset(&self) {
        self.sequence.store(1, Relaxed);
        self.active.store(0, Relaxed);
    }
}

/// Sends one frame, sealed with the lane's next sequence. A frame that starts
/// a server step (`starts`: BATCH, READ or WRITE) first rings the doorbell over TLS
/// when the lane has been idle longer than the doorbell interval: a server
/// past its keep-warm sleeps on TLS. `doorbell` supplies the ring's request ID.
///
/// # Safety
/// The verbs context, its registered slab and control stay live through
/// return, and the caller owns the lane's send CQ.
pub(crate) unsafe fn send(
    lane: &Lane,
    context: *const verbs::Context,
    frame: &mut protocol::Uplink,
    starts: bool,
    doorbell: impl FnOnce() -> u64,
) -> c_int {
    // SAFETY: the caller's retained context and queue pair.
    let r = unsafe { verbs::Runtime::new(context) };
    if starts && r.now() - f64::from_bits(lane.active.load(Relaxed)) > DOORBELL {
        let ring = transfer_request(
            protocol::TLShareOperationDoorbell as u64,
            doorbell(),
            0,
            0,
            0,
        );
        // SAFETY: the reader binds its own fixed control for this operation.
        let Some(control) = (unsafe { r.c.control.as_ref() }) else {
            return libc::EINVAL;
        };
        // SAFETY: the callback reads only this initialized stack request.
        let code = unsafe { control.transfer(ring.as_ptr().cast_mut(), ring.len(), true, None) };
        if code != 0 {
            return code;
        }
    }
    frame.sequence = lane.sequence.fetch_add(1, Relaxed);
    let mut bytes = [0; FRAME];
    protocol::encode_uplink(frame, &mut bytes, crate::crc::checksum);
    // Just before the post, never at its completion: the server cannot finish
    // the step this SEND belongs to before it arrives, so the stamp precedes
    // the server's idle start however late either thread runs.
    lane.active.store(r.now().to_bits(), Relaxed);
    // SAFETY: as above; the caller owns the send CQ through the completion.
    unsafe { verbs::send_uplink(context, &bytes) }
}

/// Stamps the idle clock just before a write data SEND post: a write's last
/// message, like an uplink frame, precedes the server's idle start.
///
/// # Safety
/// The verbs context and its queue pair stay live through return.
#[inline]
pub(crate) unsafe fn stamp(lane: &Lane, context: *const verbs::Context) {
    // SAFETY: the caller's retained context and queue pair.
    let r = unsafe { verbs::Runtime::new(context) };
    lane.active.store(r.now().to_bits(), Relaxed);
}

#[cfg(test)]
#[path = "uplink_tests.rs"]
mod tests;
