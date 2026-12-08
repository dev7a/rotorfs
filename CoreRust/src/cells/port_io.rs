//! What the extension's operations (port_batch.rs, port_read.rs,
//! port_write.rs) borrow of their lane: its port to the Agent (port.rs), the
//! pool over the slab of the port's region, and the lane's part of what the
//! Agent does not do for it, the doorbell and its own liveness.
//!
//! The doorbell. The Agent owns the queue pair, and the doorbell stays the
//! extension's: before an OPEN on a port that may have gone idle
//! (`Port::quiet`) the operation sends one Doorbell request over the lane's
//! TLS control, with an ID its reader draws as it draws a request's. The
//! bytes pass the Agent's relay, which wakes the Agent's lane thread, and
//! reach the server, which they wake past its keep-warm. A request opened
//! while another is open finds both awake and never rings.
//!
//! Liveness. The Agent ends a lane it lost, and one whose server it found
//! at fault, by the region's state, which every call of the port reads.
//! What only the extension can see ends a wait through its `live`
//! (`liveness`): its reader stopped, its lane is fenced, or its control
//! ended or carries bytes nobody asked for. An OPEN's wait for a place in
//! the region's ring is one of those waits (port.rs).
use super::{
    pool::Pool,
    port::{Port, Seat},
};
use crate::{cell, control::Control, protocol, response::transfer_request, verbs};
use std::{cell::Cell, ffi::c_int};

const CELL: usize = protocol::TLShareCellBytes as usize;

/// What one operation borrows from its lane's reader.
pub(crate) struct Io<'a> {
    /// The lane's port to the Agent.
    pub(crate) port: &'a Port,
    /// The pool over the slab of the port's region, the same for every
    /// operation of the port.
    pub(crate) pool: &'a Pool,
    /// The lane's TLS control, which a doorbell goes over.
    pub(crate) control: &'a Control,
    /// Draws the request ID of a doorbell, as it draws a request's.
    pub(crate) doorbell: &'a dyn Fn() -> u64,
    /// Asked by each wait of the port after a slice that brought no change:
    /// zero, or the errno that ends the wait and the port (`liveness`). It
    /// runs under the lock of the seat that waits, and calls nothing of the
    /// port.
    pub(crate) live: &'a dyn Fn() -> c_int,
}
impl Io<'_> {
    /// Whether the pool's slots are the port's: each is a slot of the
    /// region's slab, at the place the Agent's mapping of the slab has it.
    pub(crate) fn sound(&self) -> bool {
        self.pool.slot_bytes() >= CELL
            && self.pool.slot_bytes() == self.port.slot_bytes()
            && self.pool.at(0) == self.port.slab()
    }
    /// Rings the doorbell when the port may have gone idle, ahead of an
    /// OPEN. A port that ended, and one the Agent bound no channel to, open
    /// nothing and ring nothing. Neither does a port whose region the Agent
    /// serves no more, which ends here: the lane's control may have gone
    /// with its link, and a ring's failure is not the request's.
    fn ring(&self) -> Result<(), c_int> {
        self.port.alive()?;
        if !self.port.quiet() {
            return Ok(());
        }
        let ring = transfer_request(
            protocol::TLShareOperationDoorbell as u64,
            (self.doorbell)(),
            0,
            0,
            0,
        );
        // SAFETY: the transfer only reads this initialized stack request.
        match unsafe {
            self.control
                .transfer(ring.as_ptr().cast_mut(), ring.len(), true, None)
        } {
            0 => Ok(()),
            code => Err(code),
        }
    }
    /// Opens a read as `Port::open` does, behind a ring of the doorbell on
    /// a quiet port. The port waits for a place in the region's ring, with
    /// the lane's liveness. An error opened nothing: a failed ring's, the
    /// port's for a request it cannot take, or EIO for a port that ended,
    /// whatever ended it. A read whose lane failed fails with EIO, at its
    /// OPEN as under it, where every wait reports the port's end so.
    pub(crate) fn open(
        &self,
        id: u64,
        request: &cell::Request,
        slots: &[u16],
    ) -> Result<Seat, c_int> {
        let opened = self
            .ring()
            .and_then(|()| self.port.open(id, request, slots, self.live));
        opened.map_err(|code| match self.port.ended() {
            0 => code,
            _ => libc::EIO,
        })
    }
    /// Opens a write as `Port::open_write` does, behind a ring as `open`
    /// rings. An error opened nothing: a failed ring's or the port's, which
    /// for a port that ended is what ended it. A write hands its caller the
    /// failure's own errno.
    pub(crate) fn open_write(&self, id: u64, request: &cell::Request) -> Result<Seat, c_int> {
        self.ring()?;
        self.port.open_write(id, request, self.live)
    }
    /// Gives back the slots of a request the port closed, or never opened.
    /// A port that ended keeps them out of the pool: the Agent may still
    /// write them, and the pool goes with the region.
    pub(crate) fn give(&self, slots: &[u16]) {
        if self.port.ended() == 0 {
            self.pool.give(slots);
        }
    }
}

/// What a wait of the port asks of a lane whose reader lends `context`: EIO
/// once the reader stopped or the lane is fenced, EPROTO for control bytes nobody asked for,
/// and ECONNRESET for a control that ended, which also fences the lane and
/// marks its control failed. A control found ended is given one more slice
/// first: what the Agent stores about a request the server refused as it
/// ended the lane comes before the control's end. The port keeps a wait's
/// deadline itself.
///
/// # Safety
/// The context's stop flag and control are null or live, and its fence is
/// live, as long as the closure is.
pub(crate) unsafe fn liveness(context: &verbs::Context) -> impl Fn() -> c_int + '_ {
    // SAFETY: the caller's context, whose view is read for no post.
    let runtime = unsafe { verbs::Runtime::new(context) };
    let closing = Cell::new(false);
    move || {
        if runtime.stopped() || runtime.fenced() {
            return libc::EIO;
        }
        match runtime.live() {
            verbs::Channel::Open => 0,
            verbs::Channel::Unsolicited => libc::EPROTO,
            verbs::Channel::Closed if closing.replace(true) => runtime.lost(),
            verbs::Channel::Closed => 0,
        }
    }
}

#[cfg(test)]
#[path = "port_io_tests.rs"]
mod tests;
