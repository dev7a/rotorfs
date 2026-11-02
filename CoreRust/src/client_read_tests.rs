//! The read-transport matrix through the internal Rust engine.
//! Native I/O is deterministic; this does not simulate hardware DMA retirement.
use super::*;
use crate::crc::checksum as crc;
use crate::{
    control::Control,
    control_hooks::{self, Peer},
};
use std::{cell::UnsafeCell, collections::VecDeque, ptr, sync::LazyLock};
const BANKS: usize = 8;
const ORDER: [u32; BANKS] = [7, 3, 1, 5, 0, 6, 2, 4];
fn pattern(position: u64) -> u8 {
    position.wrapping_mul(31).wrapping_add(position / 257) as u8
}
/// pattern() repeats every 257 * 256 bytes, so any range up to a bank's
/// payload is one slice of a run computed once: fills copy it and checks
/// compare with it.
fn patterned(position: u64, length: usize) -> &'static [u8] {
    const PERIOD: u64 = 257 * 256;
    static RUN: LazyLock<Vec<u8>> = LazyLock::new(|| {
        (0..PERIOD + TLRangeDepth as u64 * TLRangePayloadBytes as u64)
            .map(pattern)
            .collect()
    });
    let at = (position % PERIOD) as usize;
    &RUN[at..at + length]
}
#[derive(Default)]
struct Fixture {
    control: Option<Box<Control>>,
    slab: Vec<u8>,
    length: usize,
    published_bytes: usize,
    copied_bytes: usize,
    id: u64,
    offset: u64,
    // Posted receives in queue order, (sequence, bank, slot, length): a SEND
    // lands in the head one. The most messages ever posted at once.
    rq: VecDeque<(u64, u32, u32, u32)>,
    most_posted: usize,
    // The current window pass's end: frames before it are awaited with
    // slack, its last without.
    window_end: u64,
    // A refusal frame landed: the rest of its group retires without slack.
    refused: bool,
    // A poll lands every posted frame of the group it waits for, not just
    // the awaited ones.
    burst: bool,
    corrupt_sequence: u64,
    corrupt_remaining: u32,
    fault: u32,
    posts: u32,
    polls: u32,
    acks: u32,
    retry_acks: u32,
    // READ frames sent.
    writes: u32,
    // Uplink frames, in order.
    frames: Vec<Uplink>,
    started: bool,
    // The server refuses the READ: its first group gets refusal frames, and
    // `refusal_fault` damages frame zero's header.
    refusal: u32,
    refusal_fault: u32,
    published: [bool; BANKS],
    reserved: [bool; BANKS],
    // Lane checks before a stream's first post, and the one the lane fails.
    checks: u32,
    fail_check: c_int,
    fail_post: bool,
    fail_poll: bool,
    fail_publish: bool,
    fail_rearm: bool,
    fail_ack: bool,
    fail_write: bool,
}
struct Harness(UnsafeCell<Fixture>);
impl Harness {
    fn new(length: usize) -> Self {
        // A made-up descriptor whose peer refuses any use.
        let control = crate::control::create(control_hooks::open(PEER)).unwrap();
        Self(UnsafeCell::new(Fixture {
            control: Some(control),
            slab: vec![0; BANKS * TLRangeDepth as usize * TLRangeSlotBytes as usize],
            id: 123,
            offset: 37,
            length,
            corrupt_sequence: u64::MAX,
            reserved: [true; BANKS],
            ..Fixture::default()
        }))
    }
    // Single test thread. Closures never reenter this harness or return borrows.
    fn state<R>(&self, call: impl FnOnce(&mut Fixture) -> R) -> R {
        // SAFETY: callbacks are synchronous, and every prior state borrow ended.
        call(unsafe { &mut *self.0.get() })
    }
    fn context(&self) -> ReadContext {
        self.state(|f| ReadContext {
            control: ClientContext {
                control: ptr::from_ref(f.control.as_deref().unwrap()),
            },
            slab: f.slab.as_mut_ptr(),
            slab_bytes: f.slab.len(),
            slot_bytes: TLRangeSlotBytes as u32,
            maximum_retries: 3,
        })
    }
    fn run(&self) -> c_int {
        let context = self.context();
        let (id, offset, length) = self.state(|f| (f.id, f.offset, f.length));
        let count =
            (length as u64).div_ceil(TLRangeDepth as u64 * TLRangePayloadBytes as u64) as usize;
        // SAFETY: harness/control/slab outlive synchronous read; fake poll
        // initializes the exact posted batch before Rust verification/publication.
        unsafe { read(&context, self, id, 17, offset, length, &ORDER[..count]) }
    }
}
impl Fixture {
    fn slot(&self, bank: u32, index: u32) -> usize {
        assert!((bank as usize) < BANKS && (index as u64) < TLRangeDepth as u64);
        (bank as usize * TLRangeDepth as usize + index as usize) * TLRangeSlotBytes as usize
    }
    fn acknowledged(&mut self, id: u64, next: u64, status: u32) -> c_int {
        assert_eq!(id, self.id);
        let messages = (self.length as u64).div_ceil(TLRangePayloadBytes as u64);
        assert!(next <= messages);
        // Every receive of the pass retired; the next window's first group
        // is posted before its ACK.
        let posted: Vec<u64> = self.rq.iter().map(|&(sequence, ..)| sequence).collect();
        let first: Vec<u64> = (next..messages.min(next + TLRangeDepth as u64)).collect();
        assert_eq!(posted, first);
        self.window_end = messages.min(next + TLRangeWindowMessages as u64);
        if status != 0 {
            assert_eq!(status, libc::EBADMSG as u32);
            assert_eq!(
                next,
                self.corrupt_sequence / TLRangeDepth as u64 * TLRangeDepth as u64
            );
            // The valid prefix was consumable through the real copy path
            // before a retry ACK could rearm any later bank.
            assert_eq!(
                self.copied_bytes,
                (next * TLRangePayloadBytes as u64) as usize
            );
            self.retry_acks += 1;
        }
        self.acks += 1;
        if self.fail_ack { libc::EIO } else { 0 }
    }
    fn uplink(&mut self, frame: &Uplink, starts: bool) -> c_int {
        self.frames.push(*frame);
        if frame.kind as u64 == TLShareUplinkRead as u64 {
            // The READ follows its first group, which the server fills.
            assert!(starts && !self.started);
            let messages = (self.length as u64).div_ceil(TLRangePayloadBytes as u64);
            let posted: Vec<u64> = self.rq.iter().map(|&(sequence, ..)| sequence).collect();
            assert_eq!(
                posted,
                (0..messages.min(TLRangeDepth as u64)).collect::<Vec<_>>()
            );
            self.window_end = messages.min(TLRangeWindowMessages as u64);
            assert_eq!(
                (frame.request, frame.handle, frame.offset, frame.length),
                (self.id, 17, self.offset, self.length as u64)
            );
            self.writes += 1;
            if self.fail_write {
                return libc::EPIPE;
            }
            self.started = true;
            return 0;
        }
        // Window ACKs never ring and carry no request.
        assert!(!starts && self.started);
        assert_eq!(frame.kind as u64, TLShareUplinkReadAck as u64);
        assert_eq!((frame.request, frame.count, frame.handle), (0, 0, 0));
        self.acknowledged(frame.ack_request, frame.ack_next, frame.ack_status)
    }
}
impl Fixture {
    fn post(&mut self, id: u64, sequence: u64, bank: u32, slot: u32, lengths: &[u32]) -> c_int {
        assert!(!lengths.is_empty() && slot as usize + lengths.len() <= TLRangeDepth as usize);
        assert_eq!((id, slot as u64), (self.id, sequence % TLRangeDepth as u64));
        assert!(
            (bank as usize) < BANKS
                && self.reserved[bank as usize]
                && !self.published[bank as usize]
        );
        // Receives queue in wire order.
        if let Some(&(last, ..)) = self.rq.back() {
            assert_eq!(sequence, last + 1);
        }
        self.posts += 1;
        if self.fail_post {
            return libc::EIO;
        }
        for (index, &length) in lengths.iter().enumerate() {
            let sequence = sequence + index as u64;
            let payload = (self.length as u64 - sequence * TLRangePayloadBytes as u64)
                .min(TLRangePayloadBytes as u64);
            assert_eq!(
                length as u64,
                size_of::<protocol::TLShareDataHeader>() as u64 + payload
            );
            self.rq
                .push_back((sequence, bank, slot + index as u32, length));
        }
        // No more than a group of messages is ever posted: the provider's cap.
        assert!(self.rq.len() <= TLRangeDepth as usize);
        self.most_posted = self.most_posted.max(self.rq.len());
        0
    }
    /// The server's next frame lands in the head receive.
    fn land(&mut self) {
        let (sequence, bank, slot, _) = self.rq.pop_front().expect("a frame lands in a receive");
        let relative = sequence * TLRangePayloadBytes as u64;
        assert!(relative < self.length as u64);
        let length = (self.length as u64 - relative).min(TLRangePayloadBytes as u64) as usize;
        let at = self.slot(bank, slot);
        let storage = &mut self.slab[at..at + TLRangeSlotBytes as usize];
        storage.fill(0);
        if self.refusal != 0 {
            // Exactly the first group, at its exact lengths.
            assert!(sequence < TLRangeDepth as u64);
            let (mut id, mut offset, mut bytes) = (self.id, self.offset + relative, length as u32);
            match self.refusal_fault {
                1 => id += 1,
                2 => offset += 1,
                3 => bytes -= 1,
                _ => (),
            }
            let status = if self.refusal_fault == 4 {
                0
            } else {
                self.refusal
            };
            crate::protocol::encode_refusal(storage, id, sequence, offset, bytes, status, crc);
            self.refused = true;
            return;
        }
        let payload = &mut storage[size_of::<protocol::TLShareDataHeader>()
            ..size_of::<protocol::TLShareDataHeader>() + length];
        payload.copy_from_slice(patterned(self.offset + relative, length));
        let mut header = DataHeader::new(self.id, sequence, self.offset + relative, length as u32)
            .checked()
            .sealed(payload);
        if sequence == self.corrupt_sequence && self.corrupt_remaining != 0 {
            self.corrupt_remaining -= 1;
            match self.fault {
                10 => header.magic = 0,
                11 => header.version = 0,
                12 => header.request_id = 0,
                13 => header.sequence = u64::MAX,
                14 => header.offset = u64::MAX,
                15 => header.length = u32::MAX,
                _ => payload[length / 2] ^= 0x80,
            }
        }
        header.encode(storage);
    }
}
impl ReadState for Harness {
    fn ready(&self) -> c_int {
        self.state(|f| {
            assert_eq!((f.posts, f.writes), (0, 0), "the check precedes every post");
            f.checks += 1;
            f.fail_check
        })
    }
    fn post(&self, id: u64, sequence: u64, bank: u32, slot: u32, lengths: &[u32]) -> c_int {
        self.state(|f| f.post(id, sequence, bank, slot, lengths))
    }
    fn poll_progress(
        &self,
        id: u64,
        sequence: u64,
        lengths: &[u32],
        progress: &mut crate::verbs::ReceiveProgress,
        wait: bool,
        until: usize,
        slack: bool,
    ) -> c_int {
        self.state(|f| {
            assert!(wait && f.started && id == f.id);
            assert!((1..=lengths.len()).contains(&until));
            // Every awaited frame but the window's last has slack; the rest
            // of a refused group retires without.
            let frame = sequence + until as u64 - 1;
            let expected = frame + 1 < f.window_end && !f.refused;
            assert_eq!(slack, expected, "frame {frame}");
            f.polls += 1;
            if f.fail_poll {
                return libc::EIO;
            }
            let land = if f.burst { lengths.len() } else { until };
            while progress.completed < land {
                // The group's frames land in order, in its posted receives.
                let index = progress.completed;
                let &(head, ..) = f.rq.front().expect("an awaited frame has a receive");
                assert_eq!(head, sequence + index as u64);
                // Each frame lands with a group of receives posted from it:
                // every frame a group ahead of it posted its refill.
                if !f.burst && f.refusal == 0 {
                    assert_eq!(
                        f.rq.len() as u64,
                        (f.window_end - head).min(3),
                        "frame {head}"
                    );
                }
                let payload = (f.length as u64 - head * TLRangePayloadBytes as u64)
                    .min(TLRangePayloadBytes as u64);
                assert_eq!(
                    lengths[index] as u64,
                    size_of::<protocol::TLShareDataHeader>() as u64 + payload
                );
                f.land();
                progress.seen[index] = true;
                progress.completed += 1;
            }
            0
        })
    }
    fn uplink(&self, frame: &mut Uplink, starts: bool) -> c_int {
        self.state(|f| f.uplink(frame, starts))
    }
    fn publish(&self, bank: u32, offset: u64, length: u32) -> bool {
        self.state(|f| {
            assert!(
                (bank as usize) < BANKS && f.reserved[bank as usize] && !f.published[bank as usize]
            );
            if f.fail_publish {
                return false;
            }
            assert!(offset >= f.offset && offset - f.offset + length as u64 <= f.length as u64);
            let mut checked = 0usize;
            let mut slot = 0;
            while checked < length as usize {
                let at = f.slot(bank, slot);
                let header = DataHeader::decode(&f.slab[at..]).unwrap();
                assert!(header.length as usize <= length as usize - checked);
                let payload = &f.slab[at + size_of::<protocol::TLShareDataHeader>()
                    ..at + size_of::<protocol::TLShareDataHeader>() + header.length as usize];
                assert!(payload == patterned(offset + checked as u64, payload.len()));
                checked += header.length as usize;
                slot += 1;
            }
            let view = crate::cache::CopyView {
                offset,
                length,
                bank,
            };
            let mut copied = vec![0xa5; length as usize];
            // SAFETY: verified bank is now CPU-owned, stable and disjoint from
            // this output. The client has ended its CRC borrow before publish.
            assert!(unsafe {
                crate::cache::copy_bytes(
                    &view,
                    f.slab.as_ptr(),
                    f.slab.len(),
                    TLRangeSlotBytes as u32,
                    offset,
                    copied.as_mut_ptr(),
                    copied.len(),
                )
            });
            assert!(copied == patterned(offset, copied.len()));
            f.copied_bytes += copied.len();
            f.published[bank as usize] = true;
            f.reserved[bank as usize] = false;
            f.published_bytes += length as usize;
            true
        })
    }
    fn discard(&self, bank: u32) {
        self.state(|f| {
            assert!(
                (bank as usize) < BANKS && !f.published[bank as usize] && f.reserved[bank as usize]
            );
            f.reserved[bank as usize] = false;
        });
    }
    fn rearm(&self, banks: &[u32]) -> bool {
        self.state(|f| {
            if f.fail_rearm {
                return false;
            }
            for &bank in banks {
                assert!((bank as usize) < BANKS && !f.published[bank as usize]);
                f.reserved[bank as usize] = true;
            }
            true
        })
    }
}
fn transfer(_: *mut u8, _: usize, _: bool, _: bool) -> Result<usize, c_int> {
    panic!("a read never uses the control channel")
}
fn control_poll(_: bool, _: c_int) -> Result<(c_int, c_int), c_int> {
    panic!("untimed transaction must not poll")
}
fn duplicate() -> Result<c_int, c_int> {
    panic!("read must not duplicate")
}
const PEER: Peer = Peer {
    transfer,
    poll: control_poll,
    duplicate,
};

#[test]
fn rdma_read_protocol_failures_and_retry_ordering() {
    let payload = TLRangePayloadBytes as usize;
    for (length, burst) in [
        (1, false),
        (4096, false),
        (16384, false),
        (payload, false),
        (2 * payload, false),
        (3 * payload + 17, false),
        (13 * payload, false),
        (14 * payload + 5, false),
        (24 * payload, false),
        (14 * payload + 5, true),
        (24 * payload, true),
    ] {
        let h = Harness::new(length);
        h.state(|f| f.burst = burst);
        assert_eq!(h.run(), 0);
        h.state(|f| {
            assert_eq!(f.published_bytes, length);
            assert!(f.rq.is_empty());
            assert_eq!(f.retry_acks, 0);
            // One ACK per twelve-message window; the request and ACKs are
            // uplink frames, with no response or Ready.
            let windows = (length as u64).div_ceil(12 * TLRangePayloadBytes as u64) as u32;
            assert_eq!(f.acks, windows);
            assert_eq!((f.writes, f.frames.len()), (1, 1 + windows as usize));
            // Each window posts its first group, then one message's receive
            // as each frame a group ahead of it lands: a group stays posted.
            let messages = (length as u64).div_ceil(TLRangePayloadBytes as u64);
            let refills: u64 = (0..windows as u64)
                .map(|window| {
                    let start = window * TLRangeWindowMessages as u64;
                    let end = messages.min(start + TLRangeWindowMessages as u64);
                    (end - start).saturating_sub(TLRangeDepth as u64)
                })
                .sum();
            assert_eq!(f.posts as u64, windows as u64 + refills);
            assert_eq!(f.most_posted as u64, messages.min(TLRangeDepth as u64));
        });
    }
    for sequence in [0, 4, 9, 12, 23] {
        let h = Harness::new(24 * payload);
        h.state(|f| {
            f.corrupt_sequence = sequence;
            f.corrupt_remaining = 1;
        });
        assert_eq!(h.run(), 0);
        h.state(|f| {
            assert_eq!(f.retry_acks, 1);
            assert_eq!(f.published_bytes, f.length);
        });
    }
    // A final partial frame keeps its exact admitted length when CRC retry
    // rewinds to it, including across the three-slot bank boundary.
    let h = Harness::new(3 * payload + 17);
    h.state(|f| {
        f.corrupt_sequence = 3;
        f.corrupt_remaining = 1;
    });
    assert_eq!(h.run(), 0);
    h.state(|f| assert_eq!((f.retry_acks, f.published_bytes), (1, f.length)));
    for fault in 10..=16 {
        let h = Harness::new(3 * payload + 17);
        h.state(|f| {
            f.corrupt_sequence = 3;
            f.corrupt_remaining = 4;
            f.fault = fault;
        });
        assert_eq!(h.run(), libc::EIO);
        h.state(|f| {
            assert_eq!(f.retry_acks, 3);
            assert_eq!(f.published_bytes, 3 * payload);
        });
    }
    // A refusal fills the first group, is read from sequence zero before the
    // next group posts, and returns its errno; a damaged one is EPROTO.
    for length in [1, payload, 3 * payload + 17, 24 * payload] {
        for fault in 0..=4 {
            let h = Harness::new(length);
            h.state(|f| {
                f.refusal = libc::EACCES as u32;
                f.refusal_fault = fault;
            });
            assert_eq!(
                h.run(),
                if fault == 0 {
                    libc::EACCES
                } else {
                    libc::EPROTO
                },
                "length {length} fault {fault}"
            );
            h.state(|f| {
                assert_eq!((f.posts, f.frames.len()), (1, 1));
                assert!(f.rq.is_empty());
                assert_eq!((f.published_bytes, f.acks), (0, 0));
            });
        }
    }
    for failure in 0..6 {
        let h = Harness::new(24 * payload);
        h.state(|f| match failure {
            0 => f.fail_post = true,
            1 => f.fail_poll = true,
            2 => f.fail_publish = true,
            3 => f.fail_rearm = true,
            4 => f.fail_ack = true,
            _ => f.fail_write = true,
        });
        let expected = match failure {
            2 => libc::ECANCELED,
            5 => libc::EPIPE,
            _ => libc::EIO,
        };
        assert_eq!(h.run(), expected);
    }
    let h = Harness::new(1);
    let mut context = h.context();
    for (offset, length, banks) in [
        (0, 0, &[][..]),
        (u64::MAX, 1, &[0][..]),
        (0, 1, &[][..]),
        (0, 4 * payload, &[0, 0][..]),
        (0, 1, &[BANKS as u32][..]),
    ] {
        assert_eq!(
            // SAFETY: retained harness/slab, immutable bank slice; malformed inputs
            // must be rejected before I/O or any bank operation.
            unsafe { read(&context, &h, 123, 17, offset, length, banks) },
            libc::EINVAL
        );
    }
    context.slab_bytes = TLRangeSlotBytes as usize - 1;
    assert_eq!(
        // SAFETY: undersized advertised slab must be rejected without accessing it.
        unsafe { read(&context, &h, 123, 17, 0, 1, &[0]) },
        libc::EINVAL
    );
    h.state(|f| assert_eq!((f.posts, f.writes), (0, 0)));
}

/// A stream checks its lane once, before its first post. A fenced lane
/// (verbs::ready answers ENOTCONN) gets no post and no READ, and the read
/// answers EIO.
#[test]
fn a_lane_that_fails_its_stream_check_posts_nothing() {
    let h = Harness::new(4096);
    assert_eq!(h.run(), 0);
    h.state(|f| assert_eq!((f.checks, f.writes), (1, 1)));
    let h = Harness::new(3 * TLRangePayloadBytes as usize);
    h.state(|f| f.fail_check = libc::ENOTCONN);
    assert_eq!(h.run(), libc::EIO);
    h.state(|f| {
        assert_eq!(f.checks, 1);
        assert_eq!((f.posts, f.polls, f.writes, f.acks), (0, 0, 0, 0));
        assert!(f.frames.is_empty() && f.published_bytes == 0);
    });
}
