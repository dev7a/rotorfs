//! The uplink state machine against a scripted receive queue and TLS channel.
//! The fake wire models what the lane relies on: one standing receive U, a
//! frame lands only while U is posted, and a completion carries its CQE fields.
//! The lane posts and polls a made-up queue pair (ibv::fake) whose requests
//! and polls reach the wire.
use super::*;
use crate::crc::checksum as crc;
use crate::ibv::{self, fake::Device};
use crate::{protocol::ReadBatchEntry, queue::Queue, server_operations};
use std::mem::offset_of;
use std::{cell::RefCell, collections::VecDeque, ffi::c_char};

const U: usize = 3 * 4096;
struct Arrival {
    frame: Vec<u8>,
    status: u32,
    opcode: u32,
    id: u64,
    length: u32,
    /// Lands at the first receive poll at or after this time, if U is posted.
    at: f64,
}
#[derive(Default)]
struct Wire {
    slab: Vec<u8>,
    now: f64,
    tick: f64,
    arrivals: VecDeque<Arrival>,
    posted: bool,
    posts: u32,
    polls: u32,
    /// (time, milliseconds, receive polls so far) of each readable() call.
    readable: Vec<(f64, c_int, u32)>,
    readable_at: Option<f64>,
    /// An unread doorbell: TLS reads as readable even after EOF.
    buffered: bool,
    closed_at: Option<(f64, c_int)>,
    closed_calls: u32,
    stopped: bool,
    /// Downlink frames sent, and the completion the pending one will have:
    /// (status, opcode, work ID), due at a time.
    sends: Vec<Vec<u8>>,
    sent: Option<((u32, u32, u64), f64)>,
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
        if send {
            // The downlink send frame is the second control frame.
            assert_eq!(bytes, w.slab[U + 4096..].as_mut_ptr());
            assert_eq!((length, id), (4096, protocol::TLShareDownlinkWorkID as u64));
            w.sends.push(w.slab[U + 4096..U + 8192].to_vec());
            return 0;
        }
        assert_eq!(bytes, w.slab[U..].as_mut_ptr(), "only U is ever posted");
        assert_eq!((length, id), (4096, protocol::TLShareUplinkWorkID as u64));
        assert!(!w.posted, "a second receive in U");
        assert!(w.slab[U..U + 4096].iter().all(|b| *b == 0), "U is zeroed");
        w.posted = true;
        w.posts += 1;
        0
    })
}
unsafe extern "C" fn poll(queue: *mut c_void, limit: c_int, out: *mut c_void) -> c_int {
    assert_eq!(limit, 1);
    if queue != ptr::dangling_mut() {
        assert_eq!(queue as usize, 2, "the receive CQ, or the send CQ");
    } else {
        return wire(|w| {
            w.polls += 1;
            let Some(((status, opcode, id), _)) = w.sent.filter(|&(_, at)| at <= w.now) else {
                return 0;
            };
            w.sent = None;
            let p = out.cast::<u8>();
            // SAFETY: the lane lends one SDK-aligned completion record.
            unsafe {
                ptr::write_unaligned(p.add(offset_of!(ibv::ibv_wc, status)).cast::<u32>(), status);
                ptr::write_unaligned(p.add(offset_of!(ibv::ibv_wc, opcode)).cast::<u32>(), opcode);
                ptr::write_unaligned(p.add(offset_of!(ibv::ibv_wc, wr_id)).cast::<u64>(), id);
            }
            1
        });
    }
    wire(|w| {
        w.polls += 1;
        let due = w.arrivals.front().is_some_and(|a| a.at <= w.now);
        if !w.posted || !due {
            return 0;
        }
        let a = w.arrivals.pop_front().unwrap();
        w.posted = false;
        w.slab[U..U + a.frame.len()].copy_from_slice(&a.frame);
        let p = out.cast::<u8>();
        // SAFETY: the lane lends one SDK-aligned completion record.
        unsafe {
            ptr::write_unaligned(
                p.add(offset_of!(ibv::ibv_wc, status)).cast::<u32>(),
                a.status,
            );
            ptr::write_unaligned(
                p.add(offset_of!(ibv::ibv_wc, opcode)).cast::<u32>(),
                a.opcode,
            );
            ptr::write_unaligned(p.add(offset_of!(ibv::ibv_wc, wr_id)).cast::<u64>(), a.id);
            ptr::write_unaligned(
                p.add(offset_of!(ibv::ibv_wc, byte_len)).cast::<u32>(),
                a.length,
            );
        }
        1
    })
}
/// The lane's queue pair: its send CQ is queue `dangling`, its receive CQ
/// queue 2.
static CALLS: ibv::fake::Calls = ibv::fake::Calls { post, poll };
/// A made-up queue pair over `slab`, `data` bytes of slots and the control
/// frames after them, and the lane's verbs context on it; `queue` must stay
/// put while the context is used.
fn lane_verbs(
    device: &mut Device,
    queue: &mut Queue,
    slab: *mut u8,
    data: usize,
    slab_bytes: usize,
) -> verbs::Context {
    *queue = device.queue(slab, slab_bytes, data, 4096);
    verbs::Context {
        native: ptr::from_mut(queue).cast(),
        send: (&raw mut device.send).cast(),
        receive: (&raw mut device.receive).cast(),
        slab,
        data,
        slab_bytes,
        slot: 4096,
        depth: 3,
        stop: ptr::null(),
        control: ptr::null(),
        fence: queue.fence,
        posts: std::ptr::null(),
    }
}
fn device() -> Box<Device> {
    Device::with_calls(
        &CALLS,
        ptr::null_mut(),
        ptr::dangling_mut(),
        2 as *mut c_void,
    )
}
/// No test's fake clock gets this far. A lane still asleep here has missed a
/// frame, so TLS reads as closed: the lane ends instead of sleeping, and
/// recording each slice, forever.
const HORIZON: f64 = 1000.;
unsafe extern "C" fn readable(_: *mut c_void, milliseconds: c_int) -> c_int {
    wire(|w| {
        if w.now > HORIZON {
            return -1;
        }
        w.readable.push((w.now, milliseconds, w.polls));
        let closed = w.closed_at.is_some_and(|(at, _)| at <= w.now);
        if w.stopped || (closed && !w.buffered) {
            return -1;
        }
        if w.buffered || w.readable_at.is_some_and(|at| at <= w.now) {
            return 1;
        }
        w.now += milliseconds as f64 / 1000.;
        0
    })
}
unsafe extern "C" fn closed(_: *mut c_void) -> c_int {
    wire(|w| {
        w.closed_calls += 1;
        if w.stopped {
            return libc::EINTR;
        }
        match w.closed_at {
            Some((at, error)) if at <= w.now => error,
            _ => 0,
        }
    })
}
unsafe extern "C" fn stopped(_: *mut c_void) -> bool {
    wire(|w| w.stopped)
}
unsafe extern "C" fn clock() -> f64 {
    wire(|w| {
        w.now += w.tick;
        w.now
    })
}
unsafe extern "C" fn no_read(_: *mut c_void, _: *mut u8, _: usize, _: f64) -> c_int {
    unreachable!()
}
unsafe extern "C" fn no_write(_: *mut c_void, _: *const u8, _: usize, _: f64) -> c_int {
    unreachable!()
}
unsafe extern "C" fn no_wait(_: *mut c_void) -> c_int {
    unreachable!("an RDMA lane waits through its uplink")
}
unsafe extern "C" fn no_finish(_: *mut c_void, _: f64) -> c_int {
    unreachable!("an RDMA lane has no terminal TCP write response")
}
unsafe extern "C" fn no_failure(_: *mut c_void, _: *const c_char, _: c_int, _: u64) {
    unreachable!()
}
unsafe extern "C" fn no_read_profile(_: *mut c_void, _: u64, _: u32) {
    unreachable!()
}
unsafe extern "C" fn no_status(_: *mut c_void, _: u32) -> c_int {
    unreachable!()
}
unsafe extern "C" fn no_fast_reads(_: *mut c_void) -> bool {
    unreachable!()
}
static IO: server_operations::Io = server_operations::Io {
    read: no_read,
    write: no_write,
    finish: no_finish,
    wait: no_wait,
    readable,
    closed,
    stopped,
    clock,
    read_failure: no_failure,
    read_profile: no_read_profile,
    injected_status: no_status,
    fast_reads: no_fast_reads,
};
/// A connected lane: U posted after the proof, as the connection does.
fn connected(tick: f64, test: impl FnOnce(&mut Lane<'_>)) {
    WIRE.with(|w| {
        *w.borrow_mut() = Wire {
            slab: vec![0xa5; U + 2 * 4096],
            now: 100.,
            tick,
            ..Wire::default()
        };
    });
    let mut device = device();
    let mut queue = device.queue(ptr::null_mut(), 0, 0, 0);
    let (slab, bytes) = wire(|w| (w.slab.as_mut_ptr(), w.slab.len()));
    let context = lane_verbs(&mut device, &mut queue, slab, U, bytes);
    // SAFETY: the fixture's slab and tables outlive the lane; one thread.
    unsafe { super::post(&context) }.unwrap();
    // SAFETY: as above.
    let mut lane = unsafe { Lane::new(&context, &IO, ptr::null_mut(), 10.) };
    test(&mut lane);
}
/// The lane's fence, which its verbs context names.
fn fence<'a>(lane: &Lane<'a>) -> &'a crate::fence::Fence {
    // SAFETY: the fixture's context and its queue's fence outlive the lane.
    unsafe { &*(*lane.verbs).fence }
}
/// The lane's made-up queue pair, which its verbs context's queue names.
fn qp(lane: &Lane<'_>) -> *mut ibv::ibv_qp {
    // SAFETY: the fixture's context names its live queue.
    unsafe { (*(*lane.verbs).native.cast::<Queue>()).qp }
}
fn sealed(u: &Uplink) -> Vec<u8> {
    let mut frame = [0; FRAME];
    protocol::encode_uplink(u, &mut frame, crc);
    frame.to_vec()
}
fn arrive(u: &Uplink, at: f64) {
    wire(|w| {
        w.arrivals.push_back(Arrival {
            frame: sealed(u),
            status: ibv::IBV_WC_SUCCESS,
            opcode: ibv::IBV_WC_RECV,
            id: protocol::TLShareUplinkWorkID as u64,
            length: 4096,
            at,
        })
    });
}
fn batch(sequence: u64, request: u64) -> Uplink {
    let mut entries = [ReadBatchEntry::default(); 12];
    entries[0] = ReadBatchEntry {
        handle: 1,
        offset: 0,
        length: 4096,
    };
    Uplink {
        kind: protocol::TLShareUplinkBatch,
        sequence,
        request,
        count: 1,
        entries,
        ..Uplink::default()
    }
}
fn ack(sequence: u64, id: u64, next: u64, status: u32) -> Uplink {
    Uplink {
        kind: protocol::TLShareUplinkReadAck,
        sequence,
        ack_request: id,
        ack_next: next,
        ack_status: status,
        ..Uplink::default()
    }
}
fn frame(idle: Result<Idle, c_int>) -> Uplink {
    match idle {
        Ok(Idle::Frame(frame)) => frame,
        _ => panic!("expected a frame"),
    }
}

#[test]
fn idle_spins_then_sleeps_and_a_doorbell_restarts_the_spin() {
    connected(0.001, |lane| {
        wire(|w| w.readable_at = Some(103.0));
        assert!(matches!(lane.idle(), Ok(Idle::Control)));
        let (calls, polls) = wire(|w| (std::mem::take(&mut w.readable), w.polls));
        let spin: Vec<_> = calls.iter().filter(|c| c.1 == 0).collect();
        let sleep: Vec<_> = calls.iter().filter(|c| c.1 == SLEEP_MILLISECONDS).collect();
        assert_eq!(spin.len() + sleep.len(), calls.len());
        // Keep-warm: TLS once per 16 uplink polls, for the whole second.
        for (index, call) in spin.iter().enumerate() {
            assert_eq!(call.2, 16 * (index as u32 + 1));
        }
        assert!(spin.len() >= 999 && sleep[0].0 - 100.0 >= 1.0 - 1e-6);
        assert!(calls.iter().position(|c| c.1 != 0).unwrap() == spin.len());
        // Asleep on TLS: one U poll per slice, and none after TLS woke it.
        for pair in sleep.windows(2) {
            assert_eq!(pair[1].2, pair[0].2 + 1);
        }
        assert_eq!(polls, sleep.last().unwrap().2);
        // The doorbell is read by the control path; the next idle() spins again.
        wire(|w| w.readable_at = Some(w.now + 0.5));
        assert!(matches!(lane.idle(), Ok(Idle::Control)));
        let calls = wire(|w| std::mem::take(&mut w.readable));
        assert!(calls.iter().all(|c| c.1 == 0));
        // Stop and TLS closure end an idle lane, and fence it.
        wire(|w| w.closed_at = Some((w.now, libc::ECONNRESET)));
        assert!(!fence(lane).is_set());
        assert!(matches!(lane.idle(), Ok(Idle::Closed)));
        assert!(fence(lane).is_set());
        fence(lane).clear();
        wire(|w| w.stopped = true);
        assert!(matches!(lane.idle(), Ok(Idle::Stopped)));
        assert!(fence(lane).is_set());
    });
}

#[test]
fn sleeping_lane_finds_an_unrung_frame_within_one_slice() {
    connected(0.001, |lane| {
        arrive(&batch(1, 7), 105.0);
        let found = frame(lane.idle());
        assert_eq!((found.sequence, found.request), (1, 7));
        let (now, calls) = wire(|w| (w.now, w.readable.clone()));
        assert!(calls.iter().any(|c| c.1 == SLEEP_MILLISECONDS));
        assert!((105.0..=105.0 + 0.25 + 0.001).contains(&now));
        assert!(wire(|w| w.posted));
    });
}

#[test]
fn frames_repost_the_uplink_before_validation() {
    connected(0.001, |lane| {
        arrive(&batch(1, 7), 0.);
        assert_eq!(frame(lane.idle()).request, 7);
        assert_eq!(wire(|w| (w.posts, w.posted)), (2, true));
        // A corrupted frame still frees U before the lane ends.
        let mut bad = sealed(&batch(2, 8));
        bad[100] ^= 1;
        wire(|w| {
            w.arrivals.push_back(Arrival {
                frame: bad,
                status: ibv::IBV_WC_SUCCESS,
                opcode: ibv::IBV_WC_RECV,
                id: protocol::TLShareUplinkWorkID as u64,
                length: 4096,
                at: 0.,
            })
        });
        assert_eq!(lane.idle().err(), Some(libc::EPROTO));
        assert_eq!(wire(|w| (w.posts, w.posted)), (3, true));
    });
}

#[test]
fn cqe_status_opcode_id_and_length_are_exact() {
    for fault in 0..4 {
        connected(0.001, |lane| {
            wire(|w| {
                w.arrivals.push_back(Arrival {
                    frame: sealed(&batch(1, 7)),
                    status: if fault == 0 {
                        ibv::IBV_WC_WR_FLUSH_ERR
                    } else {
                        ibv::IBV_WC_SUCCESS
                    },
                    opcode: if fault == 1 {
                        ibv::IBV_WC_SEND
                    } else {
                        ibv::IBV_WC_RECV
                    },
                    id: protocol::TLShareUplinkWorkID as u64 + u64::from(fault == 2),
                    length: 4096 - u32::from(fault == 3),
                    at: 0.,
                })
            });
            assert_eq!(lane.idle().err(), Some(libc::EPROTO), "fault {fault}");
        });
    }
}

#[test]
fn sequence_gap_duplicate_and_stale_request_id_end_the_lane() {
    for (second, valid) in [
        (batch(2, 8), true),
        (batch(3, 8), false),
        (batch(1, 8), false),
        (batch(2, 7), false),
        (batch(2, 6), false),
        (ack(2, 7, 1, 0), true),
        (ack(3, 7, 1, 0), false),
    ] {
        connected(0.001, |lane| {
            arrive(&batch(1, 7), 0.);
            arrive(&second, 0.);
            frame(lane.idle());
            let result = lane.idle();
            if valid {
                assert_eq!(frame(result), second);
            } else {
                assert_eq!(result.err(), Some(libc::EPROTO));
            }
        });
    }
    // ACKs carry no request ID, so the next batch only has to exceed the last.
    connected(0.001, |lane| {
        for u in [batch(1, 7), ack(2, 7, 1, 0), batch(3, 8)] {
            arrive(&u, 0.);
            assert_eq!(frame(lane.idle()), u);
        }
    });
}

#[test]
fn take_is_one_poll_that_never_reads_tls() {
    connected(0.001, |lane| {
        // A doorbell buffered behind its frame is left for the next idle().
        wire(|w| w.buffered = true);
        arrive(&batch(1, 7), 0.);
        frame(lane.idle());
        let (calls, polls) = wire(|w| (w.readable.len(), w.polls));
        // An empty U: one poll, no wait, no TLS.
        assert_eq!(lane.take(), Ok(None));
        assert_eq!(wire(|w| (w.readable.len(), w.polls)), (calls, polls + 1));
        // A successor taken mid-transaction, which names the batch it
        // follows: U is posted again before the frame is checked.
        let mut successor = batch(2, 8);
        successor.ack_request = 7;
        arrive(&successor, 0.);
        assert_eq!(lane.take(), Ok(Some(successor)));
        assert_eq!(wire(|w| (w.posts, w.posted)), (3, true));
        arrive(&ack(3, 7, 1, 0), 0.);
        assert_eq!(lane.take(), Ok(Some(ack(3, 7, 1, 0))));
        assert_eq!(wire(|w| w.readable.len()), calls, "take() never reads TLS");
        // TLS EOF is the read loop's liveness check, not take()'s.
        wire(|w| w.closed_at = Some((w.now, libc::ECONNRESET)));
        assert_eq!(lane.take(), Ok(None));
        assert_eq!(lane.live(), Err(libc::ECONNRESET));
    });
}

#[test]
fn an_unassigned_uplink_kind_ends_the_lane() {
    connected(0.001, |lane| {
        arrive(&batch(1, 7), 0.);
        frame(lane.idle());
        // Kind 5 is no uplink kind: U is reposted, then the frame fails.
        let mut carried = sealed(&ack(2, 7, 1, 0));
        carried[8..12].copy_from_slice(&5_u32.to_be_bytes());
        let checksum = crc(&carried[..372]);
        carried[372..376].copy_from_slice(&checksum.to_be_bytes());
        wire(|w| {
            w.arrivals.push_back(Arrival {
                frame: carried,
                status: ibv::IBV_WC_SUCCESS,
                opcode: ibv::IBV_WC_RECV,
                id: protocol::TLShareUplinkWorkID as u64,
                length: 4096,
                at: 0.,
            })
        });
        assert_eq!(lane.take(), Err(libc::EPROTO));
        assert_eq!(wire(|w| (w.posts, w.posted)), (3, true));
    });
}

#[test]
fn buffered_doorbell_does_not_hide_eof() {
    connected(0.001, |lane| {
        wire(|w| {
            w.buffered = true;
            w.closed_at = Some((w.now, libc::ECONNRESET));
        });
        assert_eq!(lane.live(), Err(libc::ECONNRESET));
        // The EOF fenced the lane: its waits end without TLS.
        assert!(fence(lane).is_set());
        assert_eq!(lane.live(), Err(libc::ENOTCONN));
        assert_eq!(lane.take(), Ok(None));
        assert_eq!(lane.idle().err(), Some(libc::ENOTCONN));
        // Unfenced, idle() reads the doorbell first; the read then meets the
        // EOF.
        fence(lane).clear();
        assert!(matches!(lane.idle(), Ok(Idle::Control)));
    });
}

#[test]
fn uplink_post_needs_the_control_tail() {
    let mut slab = vec![0_u8; 4 * 4096];
    let mut device = device();
    let mut queue = device.queue(ptr::null_mut(), 0, 0, 0);
    for (data, bytes) in [(0, slab.len()), (3 * 4096 + 1, slab.len()), (U, U + 4095)] {
        let context = lane_verbs(&mut device, &mut queue, slab.as_mut_ptr(), data, bytes);
        // SAFETY: rejected before any post or write.
        assert_eq!(unsafe { super::post(&context) }, Err(libc::EINVAL));
    }
}

/// The completion of a downlink SEND, due at `at`.
fn sent(at: f64) {
    let completion = (
        ibv::IBV_WC_SUCCESS,
        ibv::IBV_WC_SEND,
        protocol::TLShareDownlinkWorkID as u64,
    );
    wire(|w| w.sent = Some((completion, at)));
}
fn response(id: u64, status: u32) -> [u8; size_of::<protocol::TLShareResponseWire>()] {
    let mut r = [0; size_of::<protocol::TLShareResponseWire>()];
    r[0..4].copy_from_slice(&(protocol::TLShareResponseMagic as u32).to_be_bytes());
    r[4..8].copy_from_slice(&(protocol::TLShareProtocolVersion as u32).to_be_bytes());
    r[8..12].copy_from_slice(&status.to_be_bytes());
    r[16..24].copy_from_slice(&id.to_be_bytes());
    r
}

#[test]
fn final_frame_waits_its_send_with_liveness() {
    connected(0.001, |lane| {
        // A window acknowledgement and a FINAL, each sealed into the downlink
        // send frame and waited for.
        sent(0.);
        assert_eq!(write::Downlink::window_ack(lane, 7, 12, 0), Ok(()));
        sent(0.);
        assert_eq!(
            lane.final_frame(7, true, response(7, libc::EROFS as u32)),
            Ok(())
        );
        let frames: Vec<_> = wire(|w| w.sends.clone())
            .iter()
            .map(|f| protocol::downlink(f, 7, crc).expect("a valid downlink frame"))
            .collect();
        assert_eq!(
            frames,
            [
                protocol::Downlink::window(7, 12, 0),
                protocol::Downlink::last(7, true, response(7, libc::EROFS as u32)),
            ]
        );
        // The frame is posted, never U: the lane's only receive stays U.
        assert!(wire(|w| w.posted));
    });
    // The completion must be that SEND.
    for completion in [
        (
            ibv::IBV_WC_WR_FLUSH_ERR,
            ibv::IBV_WC_SEND,
            protocol::TLShareDownlinkWorkID as u64,
        ),
        (
            ibv::IBV_WC_SUCCESS,
            ibv::IBV_WC_RECV,
            protocol::TLShareDownlinkWorkID as u64,
        ),
        (
            ibv::IBV_WC_SUCCESS,
            ibv::IBV_WC_SEND,
            protocol::TLShareUplinkWorkID as u64,
        ),
    ] {
        connected(0.001, |lane| {
            wire(|w| w.sent = Some((completion, 0.)));
            assert_eq!(
                lane.final_frame(7, false, response(7, 0)),
                Err(libc::EPROTO)
            );
        });
    }
    // The wait ends with TLS, even behind a buffered doorbell, with stop,
    // and at its deadline; it checks once per CHECK_POLLS empty polls.
    for (fault, expected) in [
        ("eof", libc::ECONNRESET),
        ("stop", libc::EINTR),
        ("deadline", libc::ETIMEDOUT),
    ] {
        connected(if fault == "deadline" { 1.0 } else { 0.001 }, |lane| {
            wire(|w| match fault {
                "eof" => {
                    w.buffered = true;
                    w.closed_at = Some((w.now, libc::ECONNRESET));
                }
                "stop" => w.stopped = true,
                _ => {}
            });
            let polls = wire(|w| w.polls);
            assert_eq!(
                write::Downlink::window_ack(lane, 7, 12, 0),
                Err(expected),
                "{fault}"
            );
            let spent = wire(|w| w.polls) - polls;
            assert!(spent >= CHECK_POLLS && spent % CHECK_POLLS == 0);
        });
    }
}

#[test]
fn write_frame_leaves_the_uplink_unposted_until_repost() {
    connected(0.001, |lane| {
        let write = Uplink {
            kind: protocol::TLShareUplinkWrite,
            sequence: 1,
            request: 7,
            handle: 1,
            count: 1,
            length: 1,
            ..Uplink::default()
        };
        arrive(&write, 0.);
        assert_eq!(frame(lane.idle()), write);
        // The write's data receives, not U, take what follows.
        assert_eq!(wire(|w| (w.posts, w.posted)), (1, false));
        wire(|w| w.slab[U..U + 4096].fill(0xa5));
        assert_eq!(lane.repost(), Ok(()));
        // U is zeroed and posted again, alone, before the FINAL.
        assert!(wire(|w| w.posted && w.posts == 2));
        arrive(&batch(2, 8), 0.);
        assert_eq!(frame(lane.idle()), batch(2, 8));
    });
}

/// An idle lane checks itself with each TLS check: once its queue pair's
/// state reads ERR, as the provider's poll leaves it after the kernel's
/// error, the lane is fenced and its idle wait ends with ENOTCONN, before
/// TLS is read, and U is never posted again.
#[test]
fn an_idle_lane_whose_queue_pair_errored_is_fenced() {
    connected(0.001, |lane| {
        // SAFETY: the fixture's made-up queue pair, polled by this thread.
        unsafe { (*qp(lane)).state = ibv::IBV_QPS_ERR };
        assert_eq!(lane.idle().err(), Some(libc::ENOTCONN));
        assert!(fence(lane).is_set());
        assert_eq!(
            wire(|w| (w.readable.len(), w.polls)),
            (0, KEEP_WARM_CONTROL_POLLS)
        );
        let posts = wire(|w| w.posts);
        assert_eq!(lane.repost(), Err(libc::ENOTCONN));
        assert_eq!(wire(|w| w.posts), posts);
    });
}

/// An error completion on U fences the lane: the take fails, and U is not
/// posted again.
#[test]
fn an_error_completion_on_u_fences_the_lane() {
    connected(0.001, |lane| {
        wire(|w| {
            w.arrivals.push_back(Arrival {
                frame: Vec::new(),
                status: ibv::IBV_WC_WR_FLUSH_ERR,
                opcode: ibv::IBV_WC_RECV,
                id: protocol::TLShareUplinkWorkID as u64,
                length: 4096,
                at: 0.,
            })
        });
        assert_eq!(lane.take(), Err(libc::EPROTO));
        assert!(fence(lane).is_set());
        assert_eq!(lane.repost(), Err(libc::ENOTCONN));
        assert_eq!(wire(|w| w.posts), 1);
    });
}
