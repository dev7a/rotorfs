//! One RDMA lane's uplink: the standing receive U, the idle wait, frame
//! validation and the write downlink. The lane thread is the only consumer
//! of its CQs. A frame is copied out of U before U is reposted, and no
//! reference to U or the downlink send frame survives a call. Every post
//! loads the lane's fence (fence::Fence); the lane sets it once its channel
//! ends or its queue pair's state reads ERR, and a fenced lane leaves its idle
//! wait.
use crate::{
    protocol::{self, Downlink, Uplink},
    server_operations::Io,
    verbs, write,
};
use std::{
    ffi::{c_int, c_void},
    ptr,
};

const FRAME: usize = protocol::TLShareControlFrameBytes as usize;
/// Keep-warm checks TLS once per this many empty uplink polls.
const KEEP_WARM_CONTROL_POLLS: u32 = 16;
/// A downlink SEND's wait checks TLS and its deadline once per this many.
const CHECK_POLLS: u32 = 1024;
/// A sleeping lane wakes on TLS, and polls U once per slice in case a
/// client missed its doorbell (TLStopPollMilliseconds).
const SLEEP_MILLISECONDS: c_int = 250;

/// Zeroes U and posts it as the lane's only receive.
///
/// # Safety
/// The verbs context and its registered slab stay live through DMA or QP
/// retirement, and no other receive is posted on this QP.
pub(crate) unsafe fn post(context: *const verbs::Context) -> Result<(), c_int> {
    // SAFETY: caller's retained context, which names the lane's queue.
    let r = unsafe { verbs::Runtime::direct(context) };
    let u = region(&r)?;
    // SAFETY: U is idle: it has no posted receive, and no reference survives.
    unsafe { ptr::write_bytes(u, 0, FRAME) };
    match r.post(false, u, FRAME as u32, protocol::TLShareUplinkWorkID as u64) {
        0 => Ok(()),
        error => Err(error),
    }
}
/// U, the first control frame after the data; the downlink send frame is
/// the second.
fn region(r: &verbs::Runtime<'_, verbs::Direct>) -> Result<*mut u8, c_int> {
    control(r, 0)
}
fn control(r: &verbs::Runtime<'_, verbs::Direct>, index: usize) -> Result<*mut u8, c_int> {
    if r.c.data == 0 {
        return Err(libc::EINVAL);
    }
    r.range(r.c.data + index * FRAME, FRAME, r.c.slab_bytes)
        .ok_or(libc::EINVAL)
}

/// What woke an idle lane. It lives on the lane's stack for one step;
/// boxing the frame would allocate once per request.
#[allow(clippy::large_enum_variant)]
pub(crate) enum Idle {
    Frame(Uplink),
    /// TLS has a request (metadata or a doorbell) to read.
    Control,
    Stopped,
    Closed,
}

pub(crate) struct Lane<'a> {
    verbs: *const verbs::Context,
    io: &'a Io,
    native: *mut c_void,
    timeout: f64,
    /// The sequence the next uplink frame must carry.
    expected: u64,
    /// The highest request ID an uplink frame has carried.
    last: u64,
}
impl<'a> Lane<'a> {
    /// A lane whose U the connection posted after its RDMA proof.
    ///
    /// # Safety
    /// The verbs context, native table and native pointer stay live for 'a;
    /// the calling thread is the lane's only receive CQ consumer.
    pub(crate) unsafe fn new(
        verbs: *const verbs::Context,
        io: &'a Io,
        native: *mut c_void,
        timeout: f64,
    ) -> Self {
        Self {
            verbs,
            io,
            native,
            timeout,
            expected: 1,
            last: 0,
        }
    }
    pub(crate) fn clock(&self) -> f64 {
        // SAFETY: process-lifetime native clock has no borrowed state.
        unsafe { (self.io.clock)() }
    }
    fn readable(&self, milliseconds: c_int) -> c_int {
        // SAFETY: retained native channel; the callback borrows nothing.
        unsafe { (self.io.readable)(self.native, milliseconds) }
    }
    /// The lane's verbs runtime, on its own queue.
    fn runtime(&self) -> verbs::Runtime<'_, verbs::Direct> {
        // SAFETY: the retained context, which names the lane's queue.
        unsafe { verbs::Runtime::direct(self.verbs) }
    }
    /// The lane's channel ended or the lane is stopping: the lane is fenced.
    fn ended(&self) -> Idle {
        self.runtime().fence();
        // SAFETY: atomic native cancellation observation.
        if unsafe { (self.io.stopped)(self.native) } {
            Idle::Stopped
        } else {
            Idle::Closed
        }
    }
    /// Ok while TLS is open, the lane is not stopping and it is not fenced.
    /// Unlike `readable`, this sees a closed channel behind buffered bytes,
    /// such as a doorbell that arrived after its frame. A closed channel
    /// fences the lane; a fenced lane fails with ENOTCONN.
    pub(crate) fn live(&self) -> Result<(), c_int> {
        let r = self.runtime();
        if r.fenced() {
            return Err(libc::ENOTCONN);
        }
        // SAFETY: retained native channel; the probe consumes no bytes.
        match unsafe { (self.io.closed)(self.native) } {
            0 => Ok(()),
            error => {
                r.fence();
                Err(error)
            }
        }
    }
    /// An idle lane's check, between polls of U on this thread: ENOTCONN once
    /// the lane is fenced or its queue pair's state reads ERR, which fences
    /// it.
    fn usable(&self) -> Result<(), c_int> {
        let r = self.runtime();
        if r.fenced() || r.errored() {
            return Err(libc::ENOTCONN);
        }
        Ok(())
    }
    /// How long a transaction's waits may take.
    pub(crate) fn timeout(&self) -> f64 {
        self.timeout
    }
    /// One poll of the receive CQ, never waiting. A frame is reposted before
    /// validation, except a WRITE, whose data must land in the write receives
    /// instead. A read transaction's lane loop calls this on every iteration
    /// and never reads TLS: a buffered doorbell waits for the next idle(), and
    /// live() still sees EOF behind it.
    pub(crate) fn take(&mut self) -> Result<Option<Uplink>, c_int> {
        // SAFETY: this thread is the lane's only receive CQ consumer.
        let found = unsafe {
            verbs::take_frame(
                self.verbs,
                false,
                protocol::TLShareUplinkWorkID as u64,
                FRAME as u32,
            )
        }?;
        if !found {
            return Ok(None);
        }
        // SAFETY: retained context, as for post().
        let r = unsafe { verbs::Runtime::direct(self.verbs) };
        let u = region(&r)?;
        let mut frame = [0; FRAME];
        // SAFETY: the successful exact-length completion ended DMA into U.
        unsafe { ptr::copy_nonoverlapping(u, frame.as_mut_ptr(), FRAME) };
        if u32::from_be_bytes(frame[8..12].try_into().unwrap()) as u64
            != protocol::TLShareUplinkWrite as u64
        {
            // SAFETY: U was just consumed; the lane owns the QP's receives.
            unsafe { post(self.verbs) }?;
        }
        let frame = protocol::uplink(&frame, crate::crc::checksum).ok_or(libc::EPROTO)?;
        if frame.sequence != self.expected || (frame.request != 0 && frame.request <= self.last) {
            return Err(libc::EPROTO);
        }
        self.expected += 1;
        if frame.request != 0 {
            self.last = frame.request;
        }
        Ok(Some(frame))
    }
    /// Waits between steps: polls U and checks TLS for 1 s (keep-warm), then
    /// sleeps on TLS. CQs have no completion channel, so a sleeping lane
    /// wakes on TLS: a client idle past the doorbell interval rings first.
    /// Each TLS check also checks the lane (usable()): a fenced lane, or one
    /// whose queue pair's state reads ERR, fails with ENOTCONN.
    pub(crate) fn idle(&mut self) -> Result<Idle, c_int> {
        let warm = self.clock() + protocol::TLShareUplinkKeepWarmMilliseconds as f64 / 1000.;
        let mut polls = 0_u32;
        loop {
            if let Some(frame) = self.take()? {
                return Ok(Idle::Frame(frame));
            }
            polls = polls.wrapping_add(1);
            if polls.is_multiple_of(KEEP_WARM_CONTROL_POLLS) {
                self.usable()?;
                match self.readable(0) {
                    0 => {}
                    ready if ready > 0 => return Ok(Idle::Control),
                    _ => return Ok(self.ended()),
                }
                if self.clock() >= warm {
                    break;
                }
            }
        }
        loop {
            self.usable()?;
            match self.readable(SLEEP_MILLISECONDS) {
                0 => {}
                ready if ready > 0 => return Ok(Idle::Control),
                _ => return Ok(self.ended()),
            }
            if let Some(frame) = self.take()? {
                return Ok(Idle::Frame(frame));
            }
        }
    }
    /// Posts U again after a WRITE, once every data receive of the write has
    /// been consumed: U is then the lane's only receive, as at idle.
    pub(crate) fn repost(&self) -> Result<(), c_int> {
        // SAFETY: the lane owns the QP's receives, and none is posted.
        unsafe { post(self.verbs) }
    }
    /// A write's FINAL: its result, and the attributes its commit stat-ed.
    /// The caller has reposted U, so the client's next frame finds it.
    pub(crate) fn final_frame(
        &mut self,
        id: u64,
        refused: bool,
        response: [u8; size_of::<protocol::TLShareResponseWire>()],
    ) -> Result<(), c_int> {
        self.downlink(&Downlink::last(id, refused, response))
    }
    /// Sends one downlink frame into the client's posted downlink receive and
    /// waits for its completion, ending with TLS like every other wait.
    fn downlink(&mut self, d: &Downlink) -> Result<(), c_int> {
        // SAFETY: retained context, as for post().
        let r = unsafe { verbs::Runtime::direct(self.verbs) };
        let slot = control(&r, 1)?;
        let mut frame = [0; FRAME];
        protocol::encode_downlink(d, &mut frame, crate::crc::checksum);
        // SAFETY: the downlink send frame is idle: the previous downlink SEND
        // completed before its call returned, and the stack frame is disjoint.
        unsafe { ptr::copy_nonoverlapping(frame.as_ptr(), slot, FRAME) };
        match r.post(
            true,
            slot,
            FRAME as u32,
            protocol::TLShareDownlinkWorkID as u64,
        ) {
            0 => {}
            error => return Err(error),
        }
        let deadline = self.clock() + self.timeout;
        let mut empty = 0;
        loop {
            // SAFETY: this lane thread is the only consumer of its send CQ,
            // and no data SEND is outstanding during a write.
            if unsafe {
                verbs::take_frame(self.verbs, true, protocol::TLShareDownlinkWorkID as u64, 0)
            }? {
                return Ok(());
            }
            empty += 1;
            if empty == CHECK_POLLS {
                empty = 0;
                self.live()?;
                if self.clock() >= deadline {
                    return Err(libc::ETIMEDOUT);
                }
            }
        }
    }
}
impl write::Downlink for Lane<'_> {
    fn window_ack(&mut self, id: u64, next: u64, status: c_int) -> Result<(), c_int> {
        self.downlink(&Downlink::window(id, next, status as u32))
    }
}
#[cfg(test)]
#[path = "server_uplink_tests.rs"]
mod tests;
