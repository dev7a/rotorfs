//! The lane uplink against a fake send queue (ibv::fake), clock
//! (clock_hooks) and control channel. The frames it posts are decoded with
//! the server's own validator.
use super::*;
use crate::control::Control;
use crate::control_hooks::{self, Peer};
use crate::crc::checksum as crc;
use crate::ibv::{
    self,
    fake::{self, Device},
};
use std::mem::offset_of;
use std::{cell::RefCell, ffi::c_void, ptr};

/// The fake SEND completes this long after its post, so a stamp taken at the
/// completion would sit well after one taken just before the post.
const COMPLETION: f64 = 0.3;
#[derive(Default)]
struct Wire {
    /// Each clock read advances by 1 ms, so every read is distinct.
    now: f64,
    reads: Vec<f64>,
    /// Each posted frame, decoded, with the clock at its post.
    frames: Vec<(protocol::Uplink, f64)>,
    /// Each doorbell written to the control channel, with the clock then.
    doorbells: Vec<(Vec<u8>, f64)>,
    slab: Vec<u8>,
    completed: bool,
    fail_doorbell: bool,
}
thread_local! {static WIRE: RefCell<Wire> = RefCell::new(Wire::default());}
fn wire<R>(call: impl FnOnce(&mut Wire) -> R) -> R {
    WIRE.with(|w| call(&mut w.borrow_mut()))
}
unsafe extern "C" fn post(
    _: *mut c_void,
    send: bool,
    bytes: *mut u8,
    length: u32,
    id: u64,
) -> c_int {
    wire(|w| {
        assert!(send && w.completed, "one uplink SEND at a time");
        assert_eq!(
            (length, id),
            (FRAME as u32, protocol::TLShareUplinkWorkID as u64)
        );
        // The frame goes from the first control frame after the data banks.
        assert_eq!(bytes, w.slab[4096..].as_mut_ptr());
        let frame = protocol::uplink(&w.slab[4096..4096 + FRAME], crc).expect("a valid frame");
        w.frames.push((frame, w.now));
        w.completed = false;
        0
    })
}
unsafe extern "C" fn poll(queue: *mut c_void, limit: c_int, out: *mut c_void) -> c_int {
    assert_eq!(
        (queue, limit),
        (ptr::dangling_mut(), 1),
        "the SEND waits on the send CQ"
    );
    wire(|w| {
        if w.completed {
            return 0;
        }
        w.completed = true;
        w.now += COMPLETION;
        let p = out.cast::<u8>();
        // SAFETY: the wait lends one SDK-aligned completion record.
        unsafe {
            ptr::write_unaligned(
                p.add(offset_of!(ibv::ibv_wc, status)).cast::<u32>(),
                ibv::IBV_WC_SUCCESS,
            );
            ptr::write_unaligned(
                p.add(offset_of!(ibv::ibv_wc, opcode)).cast::<u32>(),
                ibv::IBV_WC_SEND,
            );
            ptr::write_unaligned(
                p.add(offset_of!(ibv::ibv_wc, wr_id)).cast::<u64>(),
                protocol::TLShareUplinkWorkID as u64,
            );
        }
        1
    })
}
/// This thread's raw monotonic clock.
fn clock() -> f64 {
    wire(|w| {
        w.now += 0.001;
        w.reads.push(w.now);
        w.now
    })
}
static CALLS: fake::Calls = fake::Calls { post, poll };
fn transfer(bytes: *mut u8, length: usize, writing: bool, socket: bool) -> Result<usize, c_int> {
    assert!(writing && socket, "a doorbell is one send");
    wire(|w| {
        // SAFETY: the control lends the initialized request being written.
        let request = unsafe { std::slice::from_raw_parts(bytes, length) }.to_vec();
        if w.fail_doorbell {
            return Err(libc::EPIPE);
        }
        w.doorbells.push((request, w.now));
        Ok(length)
    })
}
fn control_poll(_: bool, _: c_int) -> Result<(c_int, c_int), c_int> {
    unreachable!("a completed SEND never checks the control")
}
fn duplicate() -> Result<c_int, c_int> {
    unreachable!()
}
const CONTROL: Peer = Peer {
    transfer,
    poll: control_poll,
    duplicate,
};

struct Fixture {
    lane: Lane,
    control: Box<Control>,
    context: verbs::Context,
    next: u64,
    _device: Box<Device>,
    _view: Box<crate::resources::Resources>,
    _clock: crate::clock_hooks::Armed,
}
impl Fixture {
    fn new(now: f64) -> Self {
        WIRE.with(|w| {
            *w.borrow_mut() = Wire {
                now,
                slab: vec![0; 4096 + 2 * FRAME],
                completed: true,
                ..Wire::default()
            }
        });
        let control = crate::control::create(control_hooks::open(CONTROL)).unwrap();
        let mut device = Device::with_calls(
            &CALLS,
            ptr::null_mut(),
            ptr::dangling_mut(),
            ptr::without_provenance_mut(2),
        );
        let mut view = Box::new(wire(|w| {
            device.view(w.slab.as_mut_ptr(), w.slab.len(), 4096)
        }));
        let context = wire(|w| verbs::Context {
            native: ptr::from_mut(view.as_mut()).cast(),
            send: (&raw mut device.send).cast(),
            receive: (&raw mut device.receive).cast(),
            slab: w.slab.as_mut_ptr(),
            data: 4096,
            slab_bytes: w.slab.len(),
            slot: 4096,
            depth: 1,
            stop: ptr::null(),
            control: ptr::from_ref(control.as_ref()),
            fence: &raw const device.fence,
            posts: std::ptr::null(),
        });
        Self {
            lane: Lane::default(),
            control,
            context,
            next: 100,
            _device: device,
            _view: view,
            _clock: crate::clock_hooks::arm(clock, Some(|| unreachable!("no proof pause"))),
        }
    }
    fn send(&mut self, mut frame: protocol::Uplink, starts: bool) -> c_int {
        let next = &mut self.next;
        // SAFETY: the fixture's slab, tables and control outlive the call.
        unsafe {
            send(&self.lane, &self.context, &mut frame, starts, || {
                *next += 1;
                *next
            })
        }
    }
}
fn batch(request: u64) -> protocol::Uplink {
    let mut frame = protocol::Uplink {
        kind: protocol::TLShareUplinkBatch,
        request,
        count: 1,
        ..protocol::Uplink::default()
    };
    frame.entries[0] = protocol::ReadBatchEntry {
        handle: 3,
        offset: 0,
        length: 4096,
    };
    frame
}
fn ack(request: u64) -> protocol::Uplink {
    protocol::Uplink {
        kind: protocol::TLShareUplinkReadAck,
        ack_request: request,
        ack_next: 1,
        ..protocol::Uplink::default()
    }
}
fn at(now: f64) {
    wire(|w| w.now = now);
}

#[test]
fn first_step_after_connect_rings() {
    let mut f = Fixture::new(1000.);
    assert_eq!(f.send(batch(7), true), 0);
    wire(|w| {
        // One doorbell, before the frame: a 72-byte TLS request with a fresh
        // ID and every other field zero, which the server accepts.
        assert_eq!(w.doorbells.len(), 1);
        let (request, _) = &w.doorbells[0];
        let parsed = protocol::request(request, true).expect("a valid doorbell");
        assert_eq!(
            parsed.operation as u64,
            protocol::TLShareOperationDoorbell as u64
        );
        assert_eq!(parsed.request_id, 101);
        assert_eq!(w.frames.len(), 1);
    });
    // A reset after a reconnect rings again, however recent the last post.
    f.lane.reset();
    assert_eq!(f.send(batch(8), true), 0);
    assert_eq!(wire(|w| w.doorbells.len()), 2);
    // A failed ring sends nothing.
    f.lane.reset();
    wire(|w| w.fail_doorbell = true);
    assert_eq!(f.send(batch(9), true), libc::EPIPE);
    assert_eq!(wire(|w| w.frames.len()), 2);
    assert!(f.control.transport_failed());
}

#[test]
fn ring_threshold_follows_the_last_send_post() {
    for (gap, rings) in [(0.49, false), (0.51, true)] {
        let mut f = Fixture::new(1000.);
        assert_eq!(f.send(batch(7), true), 0);
        // The stamp is the clock read just before the post, not one taken
        // at or after the completion, which arrives COMPLETION later: stamped
        // there, the 0.51 s probe would be 0.21 s idle and not ring.
        let stamp = wire(|w| {
            let posted = w.frames[0].1;
            assert!(w.reads.contains(&posted) && *w.reads.last().unwrap() > posted);
            posted
        });
        let doorbells = wire(|w| w.doorbells.len());
        // The next idle check reads stamp + gap.
        at(stamp + gap - 0.001);
        assert_eq!(f.send(batch(8), true), 0);
        assert_eq!(wire(|w| w.doorbells.len()) - doorbells, usize::from(rings));
        // Every SEND restamps: an ACK just now keeps the next BATCH warm.
        at(stamp + gap + 0.4);
        assert_eq!(f.send(ack(8), false), 0);
        at(stamp + gap + 0.8);
        let doorbells = wire(|w| w.doorbells.len());
        assert_eq!(f.send(batch(9), true), 0);
        assert_eq!(wire(|w| w.doorbells.len()), doorbells);
    }
}

#[test]
fn acks_never_ring() {
    let mut f = Fixture::new(1000.);
    // Even a lane idle since connect sends its ACK without a doorbell: the
    // server is inside its transaction wait, which never reads TLS.
    assert_eq!(f.send(ack(7), false), 0);
    at(2000.);
    assert_eq!(f.send(ack(7), false), 0);
    wire(|w| assert!(w.doorbells.is_empty() && w.frames.len() == 2));
}

#[test]
fn sequence_advances_per_frame_and_resets_on_reset() {
    let mut f = Fixture::new(1000.);
    for (index, frame) in [batch(7), ack(7), batch(8), ack(8)].into_iter().enumerate() {
        let starts = frame.kind as u64 == protocol::TLShareUplinkBatch as u64;
        assert_eq!(f.send(frame, starts), 0);
        wire(|w| assert_eq!(w.frames[index].0.sequence, index as u64 + 1));
    }
    f.lane.reset();
    assert_eq!(f.send(batch(9), true), 0);
    wire(|w| {
        let (frame, _) = w.frames.last().unwrap();
        assert_eq!((frame.sequence, frame.request), (1, 9));
    });
}
