//! The client write engine through the production Rust verbs and uplink
//! paths. Only SDK effects (a made-up queue pair's ops, ibv::fake, and the
//! clock, clock_hooks), the control channel and the server's answers are
//! faked: a scripted server that checks
//! the exact messages each window pass sends and answers in the downlink
//! receive, as the real one does.
use super::*;
use crate::big_endian::{put_u32, put_u64};
use crate::crc::checksum as crc;
use crate::ibv::{
    self,
    fake::{self, Device},
};
use crate::protocol;
use crate::{
    control::Control,
    control_hooks::{self, Peer},
    uplink, verbs,
};
use std::mem::offset_of;
use std::{
    cell::{Cell, UnsafeCell},
    ffi::c_void,
    sync::{LazyLock, atomic::AtomicBool},
};
const ID: u64 = 71;
const HANDLE: u64 = 91;
const OFFSET: u64 = 177;
const PAYLOAD: usize = TLSharePayloadBytes as usize;
const SLOT: usize = protocol::TLShareSlotBytes as usize;
const SLOTS: usize = TLShareWriteSendSlots as usize;
const DATA: usize = SLOT * SLOTS;
const FRAME: usize = TLShareControlFrameBytes as usize;
const WINDOW: u64 = TLShareWindowMessages as u64;
const HEADER: usize = size_of::<protocol::TLShareDataHeader>();
/// The source pattern repeats every 173 * 256 bytes: one period, copied.
fn source(length: usize) -> Vec<u8> {
    const PERIOD: usize = 173 * 256;
    static RUN: LazyLock<Vec<u8>> =
        LazyLock::new(|| (0..PERIOD).map(|i| (i * 17 + i / 173) as u8).collect());
    let mut source = vec![0; length];
    for chunk in source.chunks_mut(PERIOD) {
        chunk.copy_from_slice(&RUN[..chunk.len()]);
    }
    source
}
/// How the scripted server or the SDK misbehaves.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Fault {
    None,
    /// The WRITE frame's post fails.
    UplinkPost,
    /// A data SEND post fails.
    DataPost,
    /// A data SEND completion fails.
    DataPoll,
    /// More data completions than SENDs in flight.
    DataOverflow,
    /// The downlink receive post fails.
    DownlinkPost,
    /// The downlink receive completion fails.
    DownlinkPoll,
    /// The downlink frame fails its checksum.
    Checksum,
    /// The downlink frame names another write.
    Foreign,
    /// A window acknowledgement names the wrong window end.
    WindowEnd,
    /// The FINAL names another handle.
    Handle,
    /// A successful FINAL arrives before the last window.
    EarlyFinal,
    /// The control channel closes while the client waits for data SENDs.
    ClosedSending,
    /// The control channel closes while the client waits for its downlink.
    ClosedWaiting,
}
struct Fixture {
    control: Box<Control>,
    lane: uplink::Lane,
    source: Vec<u8>,
    slab: Vec<u8>,
    stop: AtomicBool,
    length: usize,
    /// The file ranges the data fills: one at OFFSET unless a test names
    /// others.
    extents: Vec<protocol::WriteExtent>,
    /// The WRITE frame the server received, and whether its SEND awaits its
    /// completion.
    request: Option<protocol::Uplink>,
    uplink_pending: bool,
    downlink_posted: bool,
    /// The pass the server expects: messages [start, end).
    window: (u64, u64),
    sent: Vec<u64>,
    pending: Vec<usize>,
    hashes: [u32; SLOTS],
    posts: usize,
    answers: usize,
    doorbells: usize,
    clock: f64,
    last_post: f64,
    /// Scripted answers: EBADMSG window acknowledgements from retry_sequence,
    /// a refusal, or the FINAL's status and transferred bytes.
    retries: u32,
    seen: u32,
    retry_sequence: u64,
    refuse: c_int,
    refuse_after: u64,
    final_status: c_int,
    final_bytes: u64,
    fault: Fault,
    /// The lane's queue pair, whose posts and polls reach this fixture, and
    /// the view the context lends it through.
    device: Box<Device>,
    view: Box<crate::resources::Resources>,
}
struct Harness(UnsafeCell<Fixture>);
impl Harness {
    fn new(length: usize) -> Self {
        let control = crate::control::create(control_hooks::open(PEER)).unwrap();
        Self(UnsafeCell::new(Fixture {
            control,
            lane: uplink::Lane::default(),
            source: source(length.max(1)),
            slab: vec![0; DATA + 2 * FRAME],
            stop: AtomicBool::new(false),
            length,
            extents: if length == 0 {
                Vec::new()
            } else {
                vec![protocol::WriteExtent {
                    offset: OFFSET,
                    length: length as u64,
                }]
            },
            request: None,
            uplink_pending: false,
            downlink_posted: false,
            window: (0, 0),
            sent: Vec::new(),
            pending: Vec::new(),
            hashes: [0; SLOTS],
            posts: 0,
            answers: 0,
            doorbells: 0,
            clock: 100.0,
            last_post: 0.0,
            retries: 0,
            seen: 0,
            retry_sequence: 1,
            refuse: 0,
            refuse_after: 0,
            final_status: 0,
            final_bytes: length as u64,
            fault: Fault::None,
            device: Device::with_calls(&CALLS, ptr::null_mut(), ptr::null_mut(), ptr::null_mut()),
            view: Box::default(),
        }))
    }
    fn state<R>(&self, call: impl FnOnce(&mut Fixture) -> R) -> R {
        // SAFETY: single-thread fixture; no closure reenters or returns references.
        call(unsafe { &mut *self.0.get() })
    }
    fn context<'a>(&'a self, doorbell: &'a dyn Fn() -> u64) -> WriteContext<'a> {
        // SAFETY: the fixture outlives the context; the lane is never moved.
        let lane = unsafe { &(*self.0.get()).lane };
        let harness = ptr::from_ref(self).cast_mut().cast();
        self.state(|f| {
            // The data SENDs and their CQ name the harness; the downlink's
            // receive CQ is the null one.
            f.device.native = harness;
            f.device.send_tag = harness;
            *f.view = f.device.view(f.slab.as_mut_ptr(), f.slab.len(), DATA);
        });
        self.state(|f| WriteContext {
            control: ClientContext {
                control: ptr::from_ref(f.control.as_ref()),
            },
            maximum_retries: TLShareMaximumRetries as u32,
            uplink: lane,
            doorbell,
            transport: verbs::Context {
                native: ptr::from_mut(f.view.as_mut()).cast(),
                send: (&raw mut f.device.send).cast(),
                receive: (&raw mut f.device.receive).cast(),
                slab: f.slab.as_mut_ptr(),
                data: DATA,
                slab_bytes: f.slab.len(),
                slot: SLOT as u32,
                depth: TLShareDepth as u32,
                stop: ptr::from_ref(&f.stop),
                control: ptr::from_ref(f.control.as_ref()),
                fence: &raw const f.device.fence,
                posts: std::ptr::null(),
            },
        })
    }
    fn run(&self) -> ClientResult {
        let doorbell = || 5000;
        let context = self.context(&doorbell);
        let (length, source, extents) = self.state(|f| {
            f.request = None;
            f.window = (0, 0);
            f.seen = 0;
            (f.length, f.source.as_ptr(), f.extents.clone())
        });
        let mut segments: Vec<Segment> = (0..75)
            .map(|_| Segment {
                bytes: ptr::null(),
                length: 0,
            })
            .collect();
        let (mut done, mut random) = (0, 4242u32);
        for i in 0..37 {
            random = random.wrapping_mul(1664525).wrapping_add(1013904223);
            let left = length - done;
            let count = if i == 36 {
                left
            } else if left > 0 {
                random as usize % (left / 2 + 1)
            } else {
                0
            };
            segments[i * 2 + 1] = Segment {
                // SAFETY: bounded immutable source allocation; no retain escapes.
                bytes: unsafe { source.add(done) },
                length: count,
            };
            done += count;
        }
        assert_eq!(done, length);
        CURRENT.set(ptr::from_ref(self));
        let _clock = crate::clock_hooks::arm(clock, Some(|| panic!("unexpected proof pause")));
        // SAFETY: complete source/slab/control lifetime, simulated DMA only via SDK adapters.
        let result = unsafe {
            write(
                &context,
                ID,
                HANDLE,
                &extents,
                segments.as_ptr(),
                segments.len(),
                length,
            )
        };
        CURRENT.set(ptr::null());
        result
    }
}
impl Fixture {
    fn messages(&self) -> u64 {
        if self.length == 0 {
            0
        } else {
            protocol::write_messages(self.length as u64)
        }
    }
    fn post(&mut self, send: bool, bytes: *mut u8, length: u32, id: u64) -> c_int {
        if !send {
            assert_eq!(bytes, self.slab[DATA + FRAME..].as_mut_ptr());
            assert_eq!(
                (length as usize, id),
                (FRAME, protocol::TLShareDownlinkWorkID as u64)
            );
            assert!(self.pending.is_empty() && !self.downlink_posted);
            assert!(self.slab[DATA + FRAME..].iter().all(|&b| b == 0));
            self.downlink_posted = true;
            return if self.fault == Fault::DownlinkPost {
                libc::EIO
            } else {
                0
            };
        }
        if length as usize == FRAME {
            assert_eq!(bytes, self.slab[DATA..].as_mut_ptr());
            assert_eq!(id, protocol::TLShareUplinkWorkID as u64);
            // The downlink receive is posted before anything the server answers.
            assert!(self.downlink_posted && self.request.is_none() && !self.uplink_pending);
            let frame = protocol::uplink(&self.slab[DATA..DATA + FRAME], crc).expect("an uplink");
            assert_eq!(
                (frame.kind as u64, frame.request, frame.handle),
                (TLShareUplinkWrite as u64, ID, HANDLE)
            );
            assert_eq!(
                (frame.offset, frame.count, frame.length),
                (0, self.extents.len(), self.length as u64)
            );
            self.request = Some(frame);
            self.window = (0, self.messages().min(WINDOW));
            if self.fault == Fault::UplinkPost {
                return libc::EIO;
            }
            self.uplink_pending = true;
            return 0;
        }
        // The WRITE frame's SEND completed before the first data SEND.
        assert!(self.request.is_some() && !self.uplink_pending);
        let at = bytes as usize - self.slab.as_ptr() as usize;
        assert_eq!(at % SLOT, 0);
        let slot = at / SLOT;
        assert!(slot < SLOTS && !self.pending.contains(&slot));
        let frame = &self.slab[at..at + SLOT];
        let header = DataHeader::decode(frame).unwrap();
        let sequence = header.sequence;
        let count = protocol::write_payload(sequence, self.extents.len(), self.length as u64);
        // Each message goes at exactly its header and payload.
        assert_eq!(length as usize, HEADER + count);
        let relative = protocol::write_data_offset(sequence) as usize;
        assert!(header.matches(ID, sequence, relative as u64, count));
        assert_eq!(id, ID.wrapping_shl(32) ^ sequence);
        let payload = &frame[HEADER..HEADER + count];
        if sequence == 0 {
            assert_eq!(
                protocol::write_extents(payload, self.extents.len(), self.length as u64),
                Some(self.extents.clone())
            );
        } else {
            assert_eq!(payload, &self.source[relative..relative + count]);
        }
        assert!(header.intact(payload) && (sequence != 0 || header.checks_payload()));
        assert!(
            frame[44..size_of::<protocol::TLShareDataHeader>()]
                .iter()
                .all(|n| *n == 0)
        );
        self.posts += 1;
        self.last_post = self.clock;
        if self.fault == Fault::DataPost {
            return libc::EIO;
        }
        assert!(self.pending.len() < TLShareDepth as usize);
        self.pending.push(slot);
        self.hashes[slot] = crc(frame);
        self.sent.push(header.sequence);
        0
    }
    fn poll_send(&mut self, limit: usize, out: *mut c_void) -> c_int {
        if self.uplink_pending {
            assert_eq!(limit, 1);
            self.uplink_pending = false;
            // SAFETY: the wait lends one SDK-aligned completion record.
            unsafe { completion(out, 0, true, protocol::TLShareUplinkWorkID as u64, 0) };
            return 1;
        }
        if self.fault == Fault::ClosedSending {
            return 0;
        }
        assert_eq!(limit, self.pending.len());
        assert!(limit > 0);
        for &slot in &self.pending {
            assert_eq!(
                self.hashes[slot],
                crc(&self.slab[slot * SLOT..(slot + 1) * SLOT])
            );
        }
        if self.fault == Fault::DataPoll {
            return -1;
        }
        if self.fault == Fault::DataOverflow {
            return limit as c_int + 1;
        }
        // Completions take time: the idle clock must not wait for them.
        self.clock += 0.3;
        self.pending.remove(0);
        // SAFETY: as above.
        unsafe { completion(out, 0, true, 0, 0) };
        1
    }
    /// The scripted server's answer to one window pass, into R.
    fn answer(&mut self) -> Result<(), ()> {
        if self.fault == Fault::ClosedWaiting {
            return Err(());
        }
        assert!(self.downlink_posted && self.pending.is_empty() && !self.uplink_pending);
        let (start, end) = self.window;
        // Exactly the pass the server posted receives for.
        assert_eq!(self.sent, (start..end).collect::<Vec<_>>());
        self.sent.clear();
        self.downlink_posted = false;
        self.answers += 1;
        let messages = self.messages();
        let mut response = [0u8; size_of::<protocol::TLShareResponseWire>()];
        let d = if self.refuse != 0 && self.answers as u64 > self.refuse_after {
            put_u32(&mut response, 0, protocol::TLShareResponseMagic as u32);
            put_u32(&mut response, 4, protocol::TLShareProtocolVersion as u32);
            put_u32(&mut response, 8, self.refuse as u32);
            put_u64(&mut response, 16, ID);
            put_u64(&mut response, 32, 5);
            protocol::Downlink::last(ID, true, response)
        } else if self.seen < self.retries {
            self.seen += 1;
            self.window = (self.retry_sequence, end);
            protocol::Downlink::window(ID, self.retry_sequence, libc::EBADMSG as u32)
        } else if end < messages && self.fault != Fault::EarlyFinal {
            self.window = (end, (end + WINDOW).min(messages));
            let next = if self.fault == Fault::WindowEnd {
                end + 1
            } else {
                end
            };
            protocol::Downlink::window(ID, next, 0)
        } else {
            put_u32(&mut response, 0, protocol::TLShareResponseMagic as u32);
            put_u32(&mut response, 4, protocol::TLShareProtocolVersion as u32);
            put_u32(&mut response, 8, self.final_status as u32);
            put_u32(&mut response, 12, protocol::TLShareItemTypeFile as u32);
            put_u64(&mut response, 16, ID);
            let handle = if self.fault == Fault::Handle {
                0
            } else {
                HANDLE
            };
            put_u64(&mut response, 24, handle);
            put_u64(&mut response, 32, 9);
            put_u64(&mut response, 40, self.final_bytes);
            put_u64(&mut response, 48, OFFSET + self.length as u64);
            put_u64(&mut response, 56, 8192);
            protocol::Downlink::last(ID, false, response)
        };
        let id = if self.fault == Fault::Foreign {
            ID + 1
        } else {
            ID
        };
        let d = protocol::Downlink { request: id, ..d };
        let r = &mut self.slab[DATA + FRAME..];
        let r: &mut [u8; FRAME] = r.try_into().unwrap();
        protocol::encode_downlink(&d, r, crc);
        if self.fault == Fault::Checksum {
            r[100] ^= 1;
        }
        if self.fault == Fault::DownlinkPoll {
            return Err(());
        }
        Ok(())
    }
}
unsafe fn harness<'a>(p: *mut c_void) -> &'a Harness {
    // SAFETY: stable synchronous test context retained through the whole operation.
    unsafe { &*p.cast() }
}
unsafe extern "C" fn post(
    p: *mut c_void,
    send: bool,
    bytes: *mut u8,
    length: u32,
    id: u64,
) -> c_int {
    // SAFETY: callback context and registered allocation remain live until return.
    unsafe { harness(p) }.state(|f| f.post(send, bytes, length, id))
}
unsafe fn completion(out: *mut c_void, index: usize, send: bool, id: u64, length: u32) {
    // SAFETY: bounded SDK storage, initialize only fields defined for successful records.
    unsafe {
        let p = out.cast::<u8>().add(index * size_of::<ibv::ibv_wc>());
        ptr::write_unaligned(
            p.add(offset_of!(ibv::ibv_wc, status)).cast::<u32>(),
            ibv::IBV_WC_SUCCESS,
        );
        ptr::write_unaligned(
            p.add(offset_of!(ibv::ibv_wc, opcode)).cast::<u32>(),
            if send {
                ibv::IBV_WC_SEND
            } else {
                ibv::IBV_WC_RECV
            },
        );
        ptr::write_unaligned(p.add(offset_of!(ibv::ibv_wc, wr_id)).cast::<u64>(), id);
        if !send {
            ptr::write_unaligned(
                p.add(offset_of!(ibv::ibv_wc, byte_len)).cast::<u32>(),
                length,
            );
        }
    }
}
unsafe extern "C" fn poll(queue: *mut c_void, limit: c_int, out: *mut c_void) -> c_int {
    if !queue.is_null() {
        // SAFETY: per-thread fixture exists for all SDK callbacks.
        return unsafe { harness(queue) }.state(|f| f.poll_send(limit as usize, out));
    }
    // SAFETY: as above; the receive CQ is identified by its null queue.
    let answered = unsafe { harness(CURRENT.get().cast_mut().cast()) }.state(|f| f.answer());
    match answered {
        Ok(()) => {
            // SAFETY: the wait lends one SDK-aligned completion record.
            unsafe {
                completion(
                    out,
                    0,
                    false,
                    protocol::TLShareDownlinkWorkID as u64,
                    FRAME as u32,
                )
            };
            1
        }
        Err(()) => {
            // SAFETY: as above.
            let closed = unsafe { harness(CURRENT.get().cast_mut().cast()) }
                .state(|f| f.fault == Fault::ClosedWaiting);
            if closed { 0 } else { -1 }
        }
    }
}
/// This thread's raw monotonic clock: the running fixture's.
fn clock() -> f64 {
    // SAFETY: the per-thread fixture outlives the write that reads it.
    unsafe { &*CURRENT.get() }.state(|f| f.clock)
}
static CALLS: fake::Calls = fake::Calls { post, poll };
thread_local! {static CURRENT:Cell<*const Harness>=const{Cell::new(ptr::null())};}
fn transfer(bytes: *mut u8, length: usize, writing: bool, socket: bool) -> Result<usize, c_int> {
    assert!(
        writing && socket,
        "an RDMA write reads nothing from the control"
    );
    // SAFETY: the control lends the initialized doorbell bytes.
    let bytes = unsafe { slice::from_raw_parts(bytes, length) };
    let ring = crate::protocol::request(bytes, false).expect("a doorbell");
    assert_eq!(
        (ring.operation as u64, ring.request_id),
        (protocol::TLShareOperationDoorbell as u64, 5000)
    );
    // SAFETY: the per-thread fixture outlives this synchronous call.
    unsafe { &*CURRENT.get() }.state(|f| {
        assert!(f.request.is_none(), "the doorbell precedes the WRITE frame");
        f.doorbells += 1;
    });
    Ok(length)
}
fn control_poll(writing: bool, timeout: c_int) -> Result<(c_int, c_int), c_int> {
    assert!(!writing && timeout == 0 && !CURRENT.get().is_null());
    // SAFETY: the per-thread fixture remains live.
    let closed = unsafe { &*CURRENT.get() }
        .state(|f| matches!(f.fault, Fault::ClosedSending | Fault::ClosedWaiting));
    Ok(if closed {
        (1, c_int::from(libc::POLLIN | libc::POLLHUP))
    } else {
        (0, 0)
    })
}
fn duplicate() -> Result<c_int, c_int> {
    Err(libc::EBADF)
}
const PEER: Peer = Peer {
    transfer,
    poll: control_poll,
    duplicate,
};
#[test]
fn scatter_gather_windows_preserve_slots_retries_and_partial_progress() {
    for length in [
        0,
        1,
        PAYLOAD,
        PAYLOAD + 1,
        3 * PAYLOAD,
        11 * PAYLOAD,
        12 * PAYLOAD,
        13 * PAYLOAD,
        25 * PAYLOAD + 37,
    ] {
        let f = Harness::new(length);
        let r = f.run();
        assert!(r.error == 0 && !r.terminal && !r.has_partial);
        f.state(|f| {
            assert!(f.pending.is_empty());
            assert_eq!(f.posts as u64, f.messages());
            // One answer per window: acknowledgements, then the FINAL.
            assert_eq!(f.answers as u64, f.messages().div_ceil(WINDOW));
            // A write of no bytes sends nothing, not even a WRITE frame.
            assert_eq!(f.request.is_some(), length > 0);
        });
    }
    for short in [false, true] {
        for retries in 1..=TLShareMaximumRetries as u32 + 1 {
            let f = Harness::new(if short { 37 } else { 13 * PAYLOAD + 11 });
            f.state(|f| {
                f.retries = retries;
                f.retry_sequence = if short { 0 } else { 1 };
            });
            let r = f.run();
            // A retry beyond the budget is a protocol error.
            assert_eq!(r.error == 0, retries <= TLShareMaximumRetries as u32);
            assert_eq!(r.terminal, r.error != 0);
            assert!(f.state(|f| f.pending.is_empty()));
        }
        for fault in [
            Fault::UplinkPost,
            Fault::DataPost,
            Fault::DataPoll,
            Fault::DataOverflow,
            Fault::DownlinkPost,
            Fault::DownlinkPoll,
            Fault::Checksum,
            Fault::Foreign,
            Fault::WindowEnd,
            Fault::Handle,
            Fault::EarlyFinal,
        ] {
            if short && [Fault::WindowEnd, Fault::EarlyFinal].contains(&fault) {
                continue;
            }
            let f = Harness::new(if short { 37 } else { 13 * PAYLOAD + 11 });
            f.state(|f| f.fault = fault);
            let r = f.run();
            assert!(
                r.error != 0 && r.terminal && !r.has_partial && !r.refused_before_data,
                "short={short} fault={fault:?}"
            );
            if fault == Fault::UplinkPost {
                // Data follows the WRITE frame's completion: a write whose
                // WRITE frame never completes sends no data.
                assert_eq!((r.error, f.state(|f| f.posts)), (libc::EIO, 0));
            }
        }
        for status in [libc::ENOSPC, libc::EBADMSG, libc::EPROTO] {
            let f = Harness::new(if short { 37 } else { PAYLOAD + 11 });
            f.state(|f| {
                f.final_status = status;
                f.final_bytes = 13;
            });
            let r = f.run();
            assert_eq!(r.error, status);
            assert!(r.has_partial);
            assert_eq!(r.terminal, status != libc::ENOSPC);
        }
        let f = Harness::new(if short { 37 } else { PAYLOAD + 11 });
        f.state(|f| {
            f.final_status = libc::ENOSPC;
            f.final_bytes = f.length as u64 + 1;
        });
        let r = f.run();
        assert!(r.error == libc::EPROTO && r.terminal && !r.has_partial);
    }
}
#[test]
fn refused_write_is_non_terminal_after_its_window_drains() {
    for messages in [1, 2, 12, 13, 30] {
        let f = Harness::new(messages * PAYLOAD - 3);
        f.state(|f| f.refuse = libc::EROFS);
        let r = f.run();
        assert!(r.error == libc::EROFS && !r.terminal && r.refused_before_data);
        assert!(!r.has_partial);
        // The client sent exactly the first window, the table and data,
        // before it saw the refusal.
        f.state(|f| {
            assert_eq!(f.posts as u64, (messages as u64 + 1).min(WINDOW));
            assert_eq!(f.answers, 1);
        });
    }
    // A refusal is a preflight answer: after an acknowledgement it is a
    // protocol error.
    let f = Harness::new(13 * PAYLOAD);
    f.state(|f| {
        f.refuse = libc::EROFS;
        f.refuse_after = 1;
    });
    let r = f.run();
    assert!(r.error == libc::EPROTO && r.terminal && !r.refused_before_data);
}
#[test]
fn final_attributes_feed_success_and_partial_paths() {
    for status in [0, libc::ENOSPC] {
        let f = Harness::new(2 * PAYLOAD + 5);
        f.state(|f| {
            f.final_status = status;
            f.final_bytes = if status == 0 { f.length as u64 } else { 7 };
        });
        let r = f.run();
        let response = crate::response::Response(r.response);
        assert!(response.valid(ID));
        assert_eq!(r.has_partial, status != 0);
        assert_eq!(
            (
                response.status(),
                response.handle(),
                response.transferred(),
                response.u64(32),
                response.u64(48),
                response.u64(56)
            ),
            (
                status,
                HANDLE,
                if status == 0 {
                    2 * PAYLOAD as u64 + 5
                } else {
                    7
                },
                9,
                OFFSET + 2 * PAYLOAD as u64 + 5,
                8192
            )
        );
    }
}
#[test]
fn each_data_post_stamps_the_idle_clock() {
    let f = Harness::new(13 * PAYLOAD);
    assert_eq!(f.run().error, 0);
    // The first step after a connect rings.
    assert_eq!(f.state(|f| f.doorbells), 1);
    // The stamp is the last data post, taken before the post: its completion
    // came 0.3 s later, and 0.45 s after the post is still warm.
    f.state(|f| f.clock = f.last_post + 0.45);
    assert_eq!(f.run().error, 0);
    assert_eq!(f.state(|f| f.doorbells), 1);
    f.state(|f| f.clock = f.last_post + 0.55);
    assert_eq!(f.run().error, 0);
    assert_eq!(f.state(|f| f.doorbells), 2);
}
#[test]
fn closed_control_fails_waits_as_transport_loss() {
    for fault in [Fault::ClosedSending, Fault::ClosedWaiting] {
        let f = Harness::new(2 * PAYLOAD);
        f.state(|f| f.fault = fault);
        let r = f.run();
        assert!(r.error != 0 && r.terminal, "{fault:?}");
        if fault == Fault::ClosedWaiting {
            assert_eq!(r.error, libc::ECONNRESET);
        }
        assert!(f.state(|f| f.control.transport_failed()));
    }
}
#[test]
fn invalid_write_borrows_preserve_the_channel() {
    let f = Harness::new(37);
    let doorbell = || 5000;
    let mut context = f.context(&doorbell);
    context.transport.data = 1;
    let source = f.state(|f| f.source.as_ptr());
    let mut segment = Segment {
        bytes: source,
        length: 37,
    };
    let range = |offset, length| protocol::WriteExtent { offset, length };
    let one = [range(OFFSET, 37)];
    // Ranges that cannot carry the data: too short, too long, empty, past
    // the signed file offsets, overlapping, or none at all.
    for extents in [
        vec![range(OFFSET, 36)],
        vec![range(OFFSET, 38)],
        vec![range(OFFSET, 0), range(OFFSET, 37)],
        vec![range(i64::MAX as u64, 37)],
        vec![range(OFFSET, 20), range(OFFSET + 19, 17)],
        Vec::new(),
    ] {
        // SAFETY: valid source; bad ranges reject before any access.
        let r = unsafe { write(&context, ID, HANDLE, &extents, &segment, 1, 37) };
        assert!(r.error == libc::EINVAL && !r.terminal);
    }
    // No data names no ranges.
    // SAFETY: as above.
    let r = unsafe { write(&context, ID, HANDLE, &one, &segment, 0, 0) };
    assert!(r.error == libc::EINVAL && !r.terminal);
    // SAFETY: valid allocation with intentionally rejected metadata; no I/O expected.
    let r = unsafe { write(&context, ID, HANDLE, &one, &segment, 1, 37) };
    assert!(r.error == libc::EINVAL && !r.terminal);
    context.transport.data = DATA;
    // A lane without a queue pair posts nothing.
    let native = std::mem::replace(&mut context.transport.native, ptr::null_mut());
    // SAFETY: as above.
    let r = unsafe { write(&context, ID, HANDLE, &one, &segment, 1, 37) };
    assert!(r.error == libc::EINVAL && !r.terminal);
    context.transport.native = native;
    segment.length = 38;
    assert_eq!(
        // SAFETY: allocation remains live; bad segment lengths reject before access.
        unsafe { write(&context, ID, HANDLE, &one, &segment, 1, 37) }.error,
        libc::EINVAL
    );
    segment = Segment {
        bytes: ptr::null(),
        length: 37,
    };
    // SAFETY: null/length combinations must be rejected before payload access.
    unsafe {
        assert_eq!(
            write(&context, ID, HANDLE, &one, &segment, 1, 37).error,
            libc::EINVAL
        );
        assert_eq!(
            write(ptr::null(), ID, HANDLE, &one, &segment, 1, 37).error,
            libc::EINVAL
        );
        assert_eq!(
            write(&context, ID, HANDLE, &one, ptr::null(), 1, 37).error,
            libc::EINVAL
        );
    }
    f.state(|f| assert!(f.posts == 0 && f.request.is_none() && f.doorbells == 0));
}

#[test]
fn scattered_ranges_go_as_their_table_and_their_data() {
    let range = |offset, length| protocol::WriteExtent { offset, length };
    // Out of file order, one range across both data payload boundaries.
    let extents = vec![
        range(9 << 30, 4096),
        range(100, PAYLOAD as u64 - 4117),
        range(3 << 20, PAYLOAD as u64 + 20),
        range(1, 1),
    ];
    let length = extents.iter().map(|e| e.length).sum::<u64>() as usize;
    let f = Harness::new(length);
    f.state(|f| f.extents = extents);
    let r = f.run();
    assert!(r.error == 0 && !r.terminal && !r.has_partial);
    f.state(|f| assert_eq!((f.posts, f.answers), (3, 1)));
    // The most ranges one table holds.
    let most = protocol::TLShareMaximumWriteExtents as u64;
    let f = Harness::new(most as usize * 3);
    f.state(|f| f.extents = (0..most).map(|i| range(i * 4096, 3)).collect());
    assert_eq!(f.run().error, 0);
    f.state(|f| assert_eq!(f.posts, 2));
}
