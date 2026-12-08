use super::{
    IBV_QPS_ERR, IBV_QPS_RTS, IBV_WC_LOC_LEN_ERR, IBV_WC_RECV, IBV_WC_SEND, IBV_WC_SUCCESS,
    IBV_WC_WR_FLUSH_ERR, LAYOUT,
    fake::{Device, Fate, Wire},
    ibv_wc, poll_cq,
};
use crate::{protocol, queue, verbs};
use std::{
    ffi::c_int,
    mem, ptr,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

/// The Swift oracle checks each SDK declaration against a literal with one
/// `check("name", actual, literal)` line; it must check exactly the literals
/// LAYOUT holds the mirrors to.
#[test]
fn swift_oracle_checks_the_same_literals() {
    let source = include_str!("../../Tests/RotorFSVerbsLayoutTests.swift");
    let mut swift: Vec<(&str, usize)> = source
        .lines()
        .filter(|line| line.trim_start().starts_with("check(\""))
        .map(|line| {
            let parsed = line
                .trim()
                .strip_prefix("check(\"")
                .and_then(|rest| rest.split_once('"'))
                .and_then(|(name, rest)| {
                    let literal = rest.strip_suffix(')')?.rsplit_once(", ")?.1;
                    Some((name, literal.parse().ok()?))
                });
            parsed.unwrap_or_else(|| panic!("unreadable oracle line: {line}"))
        })
        .collect();
    let mut rust: Vec<(&str, usize)> = LAYOUT
        .iter()
        .map(|&(name, _, literal)| (name, literal))
        .collect();
    swift.sort_unstable();
    rust.sort_unstable();
    assert_eq!(swift, rust);
}

const KEY: u32 = 0x77;
const SLOT: usize = 64;
const SLOTS: usize = 8;
const OK: u32 = IBV_WC_SUCCESS;
const SEND: u32 = IBV_WC_SEND;
const RECV: u32 = IBV_WC_RECV;

/// One end of a wire as a test drives it: its device, and a slab of SLOTS
/// slots of SLOT bytes, which outlives the device. Its posts are production
/// code's work requests (queue::send, queue::receive) and its polls the SDK's
/// dispatch.
struct End {
    device: Box<Device>,
    slab: Vec<u8>,
}
impl End {
    fn pair(entries: usize) -> (Arc<Wire>, End, End) {
        let (wire, [first, second]) = Wire::pair(KEY, entries);
        let end = |device| End {
            device,
            slab: vec![0; SLOTS * SLOT],
        };
        (wire, end(first), end(second))
    }
    fn slot(&mut self, slot: usize) -> &mut [u8] {
        &mut self.slab[slot * SLOT..][..SLOT]
    }
    /// A SEND of the first `length` bytes of `slot`, with work ID `id`.
    fn send(&mut self, slot: usize, length: usize, id: u64) -> c_int {
        let bytes = self.slot(slot).as_ptr();
        // SAFETY: the device's live queue pair and a range of the slab,
        // which the test leaves alone until the SEND completes.
        unsafe {
            queue::send(
                &raw mut self.device.qp,
                KEY,
                &self.device.fence,
                bytes,
                length as u32,
                id,
            )
        }
    }
    /// A SEND of all of `slot`, filled with `fill`.
    fn send_filled(&mut self, slot: usize, fill: u8, id: u64) -> c_int {
        self.slot(slot).fill(fill);
        self.send(slot, SLOT, id)
    }
    /// A receive into the first `length` bytes of `slot`, with work ID `id`.
    fn receive(&mut self, slot: usize, length: usize, id: u64) -> c_int {
        let bytes = self.slot(slot).as_mut_ptr();
        // SAFETY: as in send(); the test reads the range only after the
        // receive completes.
        unsafe {
            queue::receive(
                &raw mut self.device.qp,
                KEY,
                &self.device.fence,
                bytes,
                length as u32,
                id,
            )
        }
    }
    /// One poll of the send or receive completion queue for at most four
    /// records: each as (status, opcode, work ID, length).
    fn poll(&mut self, send: bool) -> Vec<(u32, u32, u64, u32)> {
        // SAFETY: integers, for which zero is valid.
        let mut records: [ibv_wc; 4] = unsafe { mem::zeroed() };
        let queue = if send {
            &raw mut self.device.send
        } else {
            &raw mut self.device.receive
        };
        // SAFETY: the device's live completion queue and four records.
        let found = unsafe { poll_cq(queue, 4, records.as_mut_ptr()) };
        records[..found as usize]
            .iter()
            .map(|record| (record.status, record.opcode, record.wr_id, record.byte_len))
            .collect()
    }
    fn state(&self) -> u32 {
        self.device.qp.state
    }
}

/// A SEND waits until the peer's oldest posted receive exists and completes
/// only then, each end's SENDs land in the order it posted them, and the two
/// directions do not wait for each other.
#[test]
fn a_send_waits_for_the_peers_oldest_receive_and_lands_in_order() {
    let (wire, mut a, mut b) = End::pair(4);
    assert_eq!((a.state(), b.state()), (IBV_QPS_RTS, IBV_QPS_RTS));
    for (slot, fill) in [(0, 0xa0), (1, 0xa1), (2, 0xa2)] {
        assert_eq!(a.send_filled(slot, fill, 10 + slot as u64), 0);
    }
    assert_eq!(b.send_filled(7, 0xb7, 70), 0);
    assert_eq!((wire.posted(0), wire.posted(1)), ((3, 0), (1, 0)));
    assert!(a.poll(true).is_empty() && b.poll(true).is_empty());

    // One receive takes the oldest SEND alone.
    assert_eq!(b.receive(4, SLOT, 24), 0);
    assert_eq!(a.poll(true), [(OK, SEND, 10, 0)]);
    assert_eq!(b.poll(false), [(OK, RECV, 24, SLOT as u32)]);
    assert_eq!(b.slot(4), [0xa0; SLOT]);
    assert_eq!((wire.posted(0), wire.posted(1)), ((2, 0), (1, 0)));
    assert!(a.poll(true).is_empty() && b.poll(false).is_empty());

    // Receives posted in another slot order take the rest in SEND order.
    assert_eq!((b.receive(6, SLOT, 26), b.receive(5, SLOT, 25)), (0, 0));
    assert_eq!(a.poll(true), [(OK, SEND, 11, 0), (OK, SEND, 12, 0)]);
    assert_eq!(
        b.poll(false),
        [(OK, RECV, 26, SLOT as u32), (OK, RECV, 25, SLOT as u32)]
    );
    assert_eq!((b.slot(6)[0], b.slot(5)[0]), (0xa1, 0xa2));

    // A receive posted before its SEND takes it as it is posted, and a
    // shorter message lands whole in a receive of its own length.
    assert!(b.poll(true).is_empty() && a.poll(false).is_empty());
    assert_eq!(a.receive(3, SLOT, 33), 0);
    assert_eq!(b.poll(true), [(OK, SEND, 70, 0)]);
    assert_eq!(a.poll(false), [(OK, RECV, 33, SLOT as u32)]);
    assert_eq!(a.slot(3), [0xb7; SLOT]);
    assert_eq!(a.receive(3, 5, 34), 0);
    assert_eq!((wire.posted(0), wire.posted(1)), ((0, 1), (0, 0)));
    b.slot(0)[..5].copy_from_slice(b"short");
    assert_eq!(b.send(0, 5, 71), 0);
    assert_eq!(a.poll(false), [(OK, RECV, 34, 5)]);
    assert_eq!(a.slot(3)[..6], *b"short\xb7");
    assert_eq!((a.state(), b.state()), (IBV_QPS_RTS, IBV_QPS_RTS));
}

/// A tap decides each SEND once, as it is posted. A held SEND keeps its
/// place: it and the SENDs its end posted after it wait, with receives
/// posted, until the wire releases them; the other end's SENDs still move.
#[test]
fn a_held_send_holds_the_ones_behind_it_until_release() {
    let (wire, mut a, mut b) = End::pair(4);
    let seen = Arc::new(Mutex::new(Vec::new()));
    let log = Arc::clone(&seen);
    wire.tap(move |end, bytes| {
        log.lock().unwrap().push((end, bytes[0]));
        if bytes[0] == 0xa1 {
            Fate::Hold
        } else {
            Fate::Deliver
        }
    });
    for slot in 0..3 {
        assert_eq!(b.receive(slot, SLOT, slot as u64), 0);
    }
    assert_eq!(a.receive(7, SLOT, 7), 0);
    for (slot, fill) in [(0, 0xa0), (1, 0xa1), (2, 0xa2)] {
        assert_eq!(a.send_filled(slot, fill, 10 + slot as u64), 0);
    }
    assert_eq!(b.send_filled(4, 0xb4, 40), 0);
    assert_eq!((wire.posted(0), wire.posted(1)), ((2, 0), (0, 2)));
    assert_eq!(a.poll(true), [(OK, SEND, 10, 0)]);
    assert_eq!(b.poll(false), [(OK, RECV, 0, SLOT as u32)]);
    assert_eq!(b.poll(true), [(OK, SEND, 40, 0)]);
    assert_eq!(a.poll(false), [(OK, RECV, 7, SLOT as u32)]);
    // Another receive moves nothing past the held SEND.
    assert_eq!(b.receive(3, SLOT, 3), 0);
    assert_eq!((wire.posted(0), wire.posted(1)), ((2, 0), (0, 3)));
    assert!(a.poll(true).is_empty() && b.poll(false).is_empty());

    wire.release();
    assert_eq!(a.poll(true), [(OK, SEND, 11, 0), (OK, SEND, 12, 0)]);
    assert_eq!(
        b.poll(false),
        [(OK, RECV, 1, SLOT as u32), (OK, RECV, 2, SLOT as u32)]
    );
    assert_eq!((b.slot(1)[0], b.slot(2)[0]), (0xa1, 0xa2));
    assert_eq!((wire.posted(0), wire.posted(1)), ((0, 0), (0, 1)));
    // The tap saw each SEND once, when it was posted.
    assert_eq!(
        *seen.lock().unwrap(),
        [(0, 0xa0), (0, 0xa1), (0, 0xa2), (1, 0xb4)]
    );
    // Releasing with nothing held changes nothing.
    wire.release();
    assert!(a.poll(true).is_empty() && b.poll(false).is_empty());
}

/// A lost SEND waits its turn like any other, completes with success and
/// takes no receive: the next SEND lands in the receive it would have taken.
#[test]
fn a_lost_send_completes_and_takes_no_receive() {
    let (wire, mut a, mut b) = End::pair(4);
    wire.tap(|_, bytes| {
        if bytes[0] == 0xa0 {
            Fate::Lose
        } else {
            Fate::Deliver
        }
    });
    assert_eq!(a.send_filled(0, 0xa0, 10), 0);
    assert_eq!(wire.posted(0), (1, 0));
    assert!(a.poll(true).is_empty());
    assert_eq!(b.receive(0, SLOT, 20), 0);
    assert_eq!(a.poll(true), [(OK, SEND, 10, 0)]);
    assert!(b.poll(false).is_empty());
    assert_eq!(b.slot(0), [0; SLOT]);
    assert_eq!((wire.posted(0), wire.posted(1)), ((0, 0), (0, 1)));

    assert_eq!(a.send_filled(1, 0xa1, 11), 0);
    assert_eq!(a.poll(true), [(OK, SEND, 11, 0)]);
    assert_eq!(b.poll(false), [(OK, RECV, 20, SLOT as u32)]);
    assert_eq!(b.slot(0), [0xa1; SLOT]);
}

/// What a tap leaves of a SEND's bytes is what lands, and the sender's own
/// bytes stay as they were. A tap that changes the length makes a message
/// of another length.
#[test]
fn a_tap_changes_what_lands() {
    let (wire, mut a, mut b) = End::pair(4);
    wire.tap(|end, bytes| {
        assert_eq!(end, 0);
        bytes[3] ^= 0xff;
        Fate::Deliver
    });
    assert_eq!(b.receive(0, SLOT, 20), 0);
    assert_eq!(a.send_filled(0, 0x0f, 10), 0);
    assert_eq!(a.poll(true), [(OK, SEND, 10, 0)]);
    assert_eq!(b.poll(false), [(OK, RECV, 20, SLOT as u32)]);
    assert_eq!(b.slot(0)[..5], [0x0f, 0x0f, 0x0f, 0xf0, 0x0f]);
    assert_eq!(a.slot(0), [0x0f; SLOT]);

    wire.tap(|_, bytes| {
        bytes.truncate(SLOT - 1);
        Fate::Deliver
    });
    assert_eq!(b.receive(1, SLOT, 21), 0);
    assert_eq!(a.send_filled(1, 0x1f, 11), 0);
    assert_eq!(a.poll(true), [(OK, SEND, 11, 0)]);
    assert_eq!(b.poll(false), [(IBV_WC_LOC_LEN_ERR, RECV, 21, SLOT as u32)]);
}

/// A message that is not of the receive's own length, shorter or longer,
/// completes the receive with IBV_WC_LOC_LEN_ERR and copies nothing, while
/// its SEND completes with success. The receiving queue pair's state reads
/// ERR once its poll returns that completion, and each later post on it is
/// taken and completes with IBV_WC_WR_FLUSH_ERR, on the wire no more than
/// the first. The sending queue pair is untouched.
#[test]
fn a_message_of_another_length_fails_its_receive_and_the_queue_pair() {
    for length in [SLOT - 1, SLOT] {
        let (wire, mut a, mut b) = End::pair(4);
        assert_eq!(b.receive(0, SLOT - 8, 20), 0);
        a.slot(0).fill(0xa0);
        assert_eq!(a.send(0, length, 10), 0);
        assert_eq!(a.poll(true), [(OK, SEND, 10, 0)]);
        assert_eq!((wire.posted(0), wire.posted(1)), ((0, 0), (0, 0)));
        // The poll that returns the error leaves the state, as the
        // provider's does, on the thread that polls.
        assert!(b.poll(true).is_empty());
        assert_eq!(b.state(), IBV_QPS_RTS);
        assert_eq!(
            b.poll(false),
            [(IBV_WC_LOC_LEN_ERR, RECV, 20, (SLOT - 8) as u32)]
        );
        assert_eq!(b.state(), IBV_QPS_ERR);
        // SAFETY: the device's queue pair, polled by this thread.
        assert!(unsafe { queue::errored(&raw const b.device.qp) });
        assert_eq!(b.slot(0), [0; SLOT]);

        assert_eq!(b.receive(1, SLOT, 21), 0);
        assert_eq!(b.send_filled(1, 0xb1, 30), 0);
        assert_eq!(wire.posted(1), (0, 0));
        assert_eq!(b.poll(true), [(IBV_WC_WR_FLUSH_ERR, SEND, 30, 0)]);
        assert_eq!(
            b.poll(false),
            [(IBV_WC_WR_FLUSH_ERR, RECV, 21, SLOT as u32)]
        );
        assert!(b.poll(true).is_empty() && b.poll(false).is_empty());
        assert!(!b.device.fence.is_set(), "the device fences nothing");

        // The sender still posts; with no receive left for it, its SEND
        // waits.
        assert_eq!(a.state(), IBV_QPS_RTS);
        assert_eq!(a.send(0, length, 11), 0);
        assert_eq!(wire.posted(0), (1, 0));
        assert!(a.poll(true).is_empty());
    }
}

/// The error flushes the queue pair's other posted receives, oldest first,
/// with IBV_WC_WR_FLUSH_ERR, behind the receive that failed, and after the
/// receives that landed before it. Its own undelivered SENDs never move.
#[test]
fn the_error_flushes_the_other_receives() {
    let (wire, mut a, mut b) = End::pair(4);
    for slot in 0..4 {
        assert_eq!(b.receive(slot, SLOT, 20 + slot as u64), 0);
    }
    assert_eq!(b.send_filled(7, 0xb7, 70), 0);
    assert_eq!(a.send_filled(0, 0xa0, 10), 0);
    assert_eq!(a.send(1, SLOT / 2, 11), 0);
    assert_eq!(a.poll(true), [(OK, SEND, 10, 0), (OK, SEND, 11, 0)]);
    assert_eq!((wire.posted(0), wire.posted(1)), ((0, 0), (1, 0)));
    assert_eq!(
        b.poll(false),
        [
            (OK, RECV, 20, SLOT as u32),
            (IBV_WC_LOC_LEN_ERR, RECV, 21, SLOT as u32),
            (IBV_WC_WR_FLUSH_ERR, RECV, 22, SLOT as u32),
            (IBV_WC_WR_FLUSH_ERR, RECV, 23, SLOT as u32),
        ]
    );
    assert_eq!(b.state(), IBV_QPS_ERR);
    assert_eq!(b.slot(0), [0xa0; SLOT]);
    assert!((1..4).all(|slot| b.slot(slot) == [0; SLOT]));

    // A receive at the other end does not draw the errored end's SEND.
    assert_eq!(a.receive(4, SLOT, 44), 0);
    assert_eq!((wire.posted(0), wire.posted(1)), ((0, 1), (1, 0)));
    assert!(a.poll(false).is_empty() && b.poll(true).is_empty());
    wire.release();
    assert!(a.poll(false).is_empty() && b.poll(true).is_empty());
}

/// A completion queue holds as many completions as it has entries, and has
/// room again once they are polled.
#[test]
fn a_completion_queue_fills_to_its_entries() {
    let (wire, mut a, mut b) = End::pair(2);
    assert_eq!((a.device.send.cqe, b.device.receive.cqe), (2, 2));
    for round in 0..3_u64 {
        for slot in 0..2 {
            assert_eq!(b.receive(slot, SLOT, 20 + slot as u64), 0);
            assert_eq!(a.send_filled(slot, round as u8, 10 + slot as u64), 0);
        }
        assert_eq!(a.poll(true), [(OK, SEND, 10, 0), (OK, SEND, 11, 0)]);
        assert_eq!(
            b.poll(false),
            [(OK, RECV, 20, SLOT as u32), (OK, RECV, 21, SLOT as u32)]
        );
    }
    assert_eq!((wire.posted(0), wire.posted(1)), ((0, 0), (0, 0)));
}

/// A completion one past a completion queue's entries fails the test: the
/// end did not poll in time. (A wire's own entry point finds it here; found
/// inside a post, the panic would end the test process.)
#[test]
#[should_panic(expected = "end 1's receive completion queue holds at most 2 completions")]
fn a_completion_past_a_full_queue_fails_the_test() {
    let (wire, mut a, mut b) = End::pair(2);
    for slot in 0..3 {
        assert_eq!(b.receive(slot, SLOT, 20 + slot as u64), 0);
    }
    assert_eq!(
        (a.send_filled(0, 0xa0, 10), a.send_filled(1, 0xa1, 11)),
        (0, 0)
    );
    wire.tap(|_, _| Fate::Hold);
    assert_eq!(a.send_filled(2, 0xa2, 12), 0);
    assert_eq!((wire.posted(0), wire.posted(1)), ((1, 0), (0, 1)));
    wire.release();
}

/// A sender that changes a SEND's bytes before it completes fails the test.
#[test]
#[should_panic(expected = "end 0 changed the bytes of SEND 0xa before it completed")]
fn a_send_whose_bytes_changed_fails_the_test() {
    let (wire, mut a, mut b) = End::pair(2);
    wire.tap(|_, _| Fate::Hold);
    assert_eq!(b.receive(0, SLOT, 20), 0);
    assert_eq!(a.send_filled(0, 0xa0, 10), 0);
    a.slot(0)[SLOT - 1] = 0;
    wire.release();
}

/// A device that drops takes what it posted off the wire, and the wire
/// outlives the test's own handle to it: the other end's posts then wait
/// and touch nothing.
#[test]
fn a_dropped_device_leaves_the_wire() {
    let (wire, mut a, mut b) = End::pair(2);
    assert_eq!((b.receive(0, SLOT, 20), b.send_filled(1, 0xb1, 21)), (0, 0));
    assert_eq!(wire.posted(1), (1, 1));
    drop(b);
    assert_eq!(wire.posted(1), (0, 0));
    drop(wire);
    assert_eq!((a.send_filled(0, 0xa0, 10), a.receive(1, SLOT, 11)), (0, 0));
    assert!(a.poll(true).is_empty() && a.poll(false).is_empty());
}

/// A pair's devices serve the verbs runtime as any made-up device does: a
/// client lane's runtime on its owner's view at one end, a share server
/// lane's on its own queue at the other. A frame crosses, and a message of
/// the wrong length is an error completion to the runtime, which fences the
/// lane and finds its queue pair's state ERR.
#[test]
fn a_pair_serves_the_verbs_runtime_at_both_ends() {
    const FRAME: usize = protocol::TLRangeFrameBytes as usize;
    /// The work ID of the frame, at either end.
    const UPLINK: u64 = 0x5550_4c49_4e4b;
    // Each lane's slab is one frame.
    let mut client_slab = vec![0_u8; FRAME];
    let mut server_slab = vec![0_u8; FRAME];
    let (wire, [mut client, mut server]) = Wire::pair(KEY, 4);
    let mut view = client.view(client_slab.as_mut_ptr(), client_slab.len(), FRAME);
    let client_context = verbs::Context {
        native: (&raw mut view).cast(),
        send: (&raw mut client.send).cast(),
        receive: (&raw mut client.receive).cast(),
        slab: client_slab.as_mut_ptr(),
        data: FRAME,
        slab_bytes: client_slab.len(),
        slot: FRAME as u32,
        stop: ptr::null(),
        control: ptr::null(),
        fence: &raw const client.fence,
    };
    let mut queue = server.queue(server_slab.as_mut_ptr(), FRAME, 0, FRAME as u32);
    let server_context = verbs::Context {
        native: (&raw mut queue).cast(),
        send: queue.send.cast(),
        receive: queue.receive.cast(),
        slab: queue.slab,
        data: 0,
        slab_bytes: FRAME,
        slot: FRAME as u32,
        stop: ptr::null(),
        control: ptr::null(),
        fence: queue.fence,
    };
    // SAFETY: the devices, view, queue and slabs outlive both contexts, and
    // this thread alone posts and polls them.
    unsafe {
        let lane = verbs::Runtime::direct(&server_context);
        // One poll of the server lane's receive queue: whether the frame
        // landed whole in its receive, or EPROTO for any other completion.
        let take = || {
            let mut values = [verbs::Completion::empty()];
            match lane.poll(server_context.receive, &mut values, 1) {
                Err(()) => Err(libc::EIO),
                Ok(0) => Ok(false),
                Ok(_) => {
                    let length = Some(FRAME as u32);
                    if lane.valid(&values[0], IBV_WC_RECV, true, length, Some(UPLINK)) {
                        Ok(true)
                    } else {
                        Err(libc::EPROTO)
                    }
                }
            }
        };
        assert_eq!(lane.post(false, queue.slab, FRAME as u32, UPLINK), 0);
        let reader = verbs::Runtime::new(&client_context);
        let frame = [0x5a; FRAME];
        client_slab.copy_from_slice(&frame);
        let sent = client_slab.as_mut_ptr();
        assert_eq!(reader.post(true, sent, FRAME as u32, UPLINK), 0);
        // The SEND completed when the frame landed in the server's receive.
        let mut values = [verbs::Completion::empty()];
        assert_eq!(reader.poll(client_context.send, &mut values, 1), Ok(1));
        assert!(reader.valid(&values[0], IBV_WC_SEND, false, None, Some(UPLINK)));
        assert_eq!(take(), Ok(true));
        assert_eq!(server_slab, frame);
        assert_eq!(take(), Ok(false));
        assert!(!lane.errored() && !reader.errored());

        assert_eq!(lane.post(false, queue.slab, FRAME as u32, UPLINK), 0);
        assert_eq!(reader.post(true, sent, 32, 9), 0);
        assert_eq!(take(), Err(libc::EPROTO));
        assert!(lane.fenced() && queue::errored(queue.qp));
        assert_eq!(
            lane.post(false, queue.slab, FRAME as u32, UPLINK),
            libc::ENOTCONN
        );
        assert!(!reader.errored() && !reader.fenced());
    }
    assert_eq!((wire.posted(0), wire.posted(1)), ((0, 0), (0, 0)));
}

/// Each end runs on its own thread, and both send and receive at once: each
/// keeps a few receives posted and a few SENDs in flight, and polls both of
/// its queues every turn. Every message arrives once, whole and in order,
/// however the threads interleave, and no completion queue overflows.
#[test]
fn two_threads_exchange_messages_in_order() {
    const MESSAGES: u64 = 2000;
    const RECEIVES: usize = 5;
    const SENDS: usize = 3;
    let (wire, a, b) = End::pair(RECEIVES);
    let run = |mut end: End, own: u8, peer: u8| {
        move || {
            let deadline = Instant::now() + Duration::from_secs(60);
            for slot in 0..RECEIVES {
                assert_eq!(end.receive(slot, SLOT, slot as u64), 0);
            }
            let (mut posted, mut completed, mut received) = (0, 0, 0);
            while completed < MESSAGES || received < MESSAGES {
                let mut moved = false;
                for (status, opcode, id, length) in end.poll(false) {
                    assert_eq!((status, opcode, length), (OK, RECV, SLOT as u32));
                    let message = end.slot(id as usize);
                    assert_eq!(message[..8], u64::to_be_bytes(received));
                    assert!(message[8..].iter().all(|&byte| byte == peer));
                    received += 1;
                    assert_eq!(end.receive(id as usize, SLOT, id), 0);
                    moved = true;
                }
                for record in end.poll(true) {
                    assert_eq!(record, (OK, SEND, completed, 0));
                    completed += 1;
                    moved = true;
                }
                while posted < MESSAGES && posted - completed < SENDS as u64 {
                    let slot = RECEIVES + (posted % SENDS as u64) as usize;
                    end.slot(slot).fill(own);
                    end.slot(slot)[..8].copy_from_slice(&u64::to_be_bytes(posted));
                    assert_eq!(end.send(slot, SLOT, posted), 0);
                    posted += 1;
                    moved = true;
                }
                if !moved {
                    assert!(Instant::now() < deadline, "the exchange stalled");
                    std::thread::yield_now();
                }
            }
            end
        }
    };
    let (a, b) = std::thread::scope(|scope| {
        let first = scope.spawn(run(a, 0xaa, 0xbb));
        let second = scope.spawn(run(b, 0xbb, 0xaa));
        (first.join().unwrap(), second.join().unwrap())
    });
    assert_eq!(
        (wire.posted(0), wire.posted(1)),
        ((0, RECEIVES), (0, RECEIVES))
    );
    assert_eq!((a.state(), b.state()), (IBV_QPS_RTS, IBV_QPS_RTS));
}
