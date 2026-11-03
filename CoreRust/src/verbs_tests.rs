//! Production verbs policy with deterministic SDK records, posted and polled
//! through a made-up queue pair's own ops (ibv::fake) on a fake clock
//! (clock_hooks). The volume concurrency suite's made-up verbs
//! (Tests/RotorFSVolumeVerbs.swift) also hand the reader ibv_wc values built
//! from the SDK's own declarations, independently checking the layout bridge.
use super::*;
use crate::control::Control;
use crate::control_hooks::{self, Peer};
use crate::ibv::fake::{self, Device};
use errno::errno;
use std::cell::{Cell, RefCell, UnsafeCell};
#[derive(Clone, Copy, Default)]
struct Record {
    status: u32,
    opcode: u32,
    length: u32,
    id: u64,
}
#[derive(Clone, Copy)]
struct Posted {
    send: bool,
    bytes: *mut u8,
    length: u32,
    id: u64,
}
#[derive(Default)]
struct Mock {
    posts: Vec<Posted>,
    polls: u32,
    clocks: u32,
    probes: u32,
    pauses: u32,
    fail_post: usize,
    empty_polls: u32,
    found: c_int,
    /// Report at most the poll's limit, as a CQ does; otherwise `found`, so
    /// a test can make the provider over-report.
    capped: bool,
    check_error: c_int,
    last_limit: c_int,
    pending: bool,
    hangup: bool,
    later: f64,
    records: [Record; protocol::TLRangeDepth as usize],
    /// Another thread's view: the poll that makes `polls` reach `fence_at`
    /// sets this fence first, as the link watcher or the control watch would.
    fence_at: u32,
    fence: Option<ptr::NonNull<crate::fence::Fence>>,
}
struct Fixture {
    mock: Box<UnsafeCell<Mock>>,
    control: Box<Control>,
    slab: Vec<u8>,
    stop: AtomicBool,
    /// The lane's queue pair, whose posts and polls reach the mock, and the
    /// view the context lends it through.
    device: Box<Device>,
    view: Box<resources::Resources>,
    _clock: crate::clock_hooks::Armed,
}
impl Fixture {
    fn new(bytes: usize) -> Self {
        let control = crate::control::create(control_hooks::open(CONTROL_IO)).unwrap();
        let mock = Box::new(UnsafeCell::new(Mock::default()));
        let native = mock.get().cast();
        let mut device = Device::with_calls(&CALLS, native, native, native);
        let mut slab = vec![0xa5; bytes];
        let view = Box::new(device.view(slab.as_mut_ptr(), slab.len(), 0));
        Self {
            mock,
            control,
            slab,
            stop: AtomicBool::new(false),
            device,
            view,
            _clock: crate::clock_hooks::arm(clock, Some(pause)),
        }
    }
    fn state<R>(&self, call: impl FnOnce(&mut Mock) -> R) -> R {
        // SAFETY: single-thread test, no state borrow crosses callbacks or escapes.
        call(unsafe { &mut *self.mock.get() })
    }
    /// A new scenario: the mock as `value`, on an unfenced lane.
    fn reset(&self, value: Mock) {
        self.state(|m| *m = value);
        self.device.fence.clear();
    }
    fn fenced(&self) -> bool {
        self.device.fence.is_set()
    }
    fn context(&mut self) -> Context {
        CURRENT.set(self.mock.get());
        Context {
            native: ptr::from_mut(self.view.as_mut()).cast(),
            send: (&raw mut self.device.send).cast(),
            receive: (&raw mut self.device.receive).cast(),
            slab: self.slab.as_mut_ptr(),
            data: self.slab.len().saturating_sub(2 * FRAME),
            slab_bytes: self.slab.len(),
            slot: 32,
            depth: protocol::TLRangeDepth as u32,
            stop: &self.stop,
            control: ptr::from_ref(self.control.as_ref()),
            fence: &raw const self.device.fence,
            posts: std::ptr::null(),
        }
    }
}
unsafe fn state<R>(p: *mut c_void, call: impl FnOnce(&mut Mock) -> R) -> R {
    // SAFETY: synchronous borrowed fixture context; callbacks never reenter.
    call(unsafe { &mut *p.cast::<Mock>() })
}
unsafe extern "C" fn post(
    p: *mut c_void,
    send: bool,
    bytes: *mut u8,
    length: u32,
    id: u64,
) -> c_int {
    // SAFETY: reader/fixture retains context and registered allocation through return.
    unsafe {
        state(p, |m| {
            m.posts.push(Posted {
                send,
                bytes,
                length,
                id,
            });
            if m.fail_post == m.posts.len() {
                libc::ENOMEM
            } else {
                0
            }
        })
    }
}
unsafe extern "C" fn poll(queue: *mut c_void, limit: c_int, out: *mut c_void) -> c_int {
    // SAFETY: live fixture context and SDK-aligned output bounded by limit.
    unsafe {
        state(queue, |m| {
            assert!(limit > 0 && limit as u64 <= protocol::TLRangeDepth as u64);
            m.polls += 1;
            m.last_limit = limit;
            if m.polls == m.fence_at
                && let Some(fence) = m.fence
            {
                fence.as_ref().set();
            }
            if m.polls <= m.empty_polls {
                return 0;
            }
            for i in 0..m.found.max(0).min(limit) as usize {
                let r = m.records[i];
                let p = out.cast::<u8>().add(i * size_of::<ibv::ibv_wc>());
                ptr::write_unaligned(
                    p.add(offset_of!(ibv::ibv_wc, status)).cast::<u32>(),
                    r.status,
                );
                // Error records initialize status only. Rust must not inspect poisoned
                // opcode/id/length padding when the completion itself failed.
                if r.status != ibv::IBV_WC_SUCCESS {
                    continue;
                }
                ptr::write_unaligned(
                    p.add(offset_of!(ibv::ibv_wc, opcode)).cast::<u32>(),
                    r.opcode,
                );
                ptr::write_unaligned(p.add(offset_of!(ibv::ibv_wc, wr_id)).cast::<u64>(), r.id);
                if r.opcode & ibv::IBV_WC_RECV != 0 {
                    ptr::write_unaligned(
                        p.add(offset_of!(ibv::ibv_wc, byte_len)).cast::<u32>(),
                        r.length,
                    );
                }
            }
            if m.capped {
                m.found.min(limit)
            } else {
                m.found
            }
        })
    }
}
/// This thread's raw monotonic clock: 0 at its first read, `later` after.
fn clock() -> f64 {
    // SAFETY: the current fixture's mock; the clock advances only on reads.
    unsafe {
        state(CURRENT.get().cast(), |m| {
            let first = m.clocks == 0;
            m.clocks += 1;
            if first { 0.0 } else { m.later }
        })
    }
}
/// This thread's proof pause, counted instead of slept.
fn pause() {
    // SAFETY: the current fixture's mock.
    unsafe { state(CURRENT.get().cast(), |m| m.pauses += 1) };
}
static CALLS: fake::Calls = fake::Calls { post, poll };
thread_local! {static CURRENT:Cell<*mut Mock>=const{Cell::new(ptr::null_mut())};}
fn control_poll(writing: bool, timeout: c_int) -> Result<(c_int, c_int), c_int> {
    assert!(!writing && timeout == 0);
    assert!(!CURRENT.get().is_null());
    // SAFETY: the fixture is live; no state borrow survives.
    unsafe {
        state(CURRENT.get().cast(), |m| {
            m.probes += 1;
            if m.check_error != 0 {
                return Err(m.check_error);
            }
            let events = if m.hangup {
                c_int::from(libc::POLLIN | libc::POLLHUP)
            } else if m.pending {
                c_int::from(libc::POLLIN)
            } else {
                0
            };
            Ok((i32::from(m.pending || m.hangup), events))
        })
    }
}
fn transfer(_: *mut u8, _: usize, _: bool, _: bool) -> Result<usize, c_int> {
    panic!("unexpected data transfer")
}
fn duplicate() -> Result<c_int, c_int> {
    panic!("unexpected duplicate")
}
const CONTROL_IO: Peer = Peer {
    transfer,
    poll: control_poll,
    duplicate,
};
/// A wait for a whole group, without slack: a lane's wait for its last frame.
unsafe fn poll_receives(context: *const Context, id: u64, sequence: u64, lengths: &[u32]) -> c_int {
    let mut progress = ReceiveProgress::default();
    // SAFETY: the caller's live fixture context.
    unsafe {
        poll_receive_progress(
            context,
            id,
            sequence,
            lengths,
            &mut progress,
            true,
            lengths.len(),
            false,
        )
    }
}
fn record(opcode: u32, length: u32, id: u64) -> Record {
    Record {
        status: ibv::IBV_WC_SUCCESS,
        opcode,
        length,
        id,
    }
}
#[test]
fn posting_bounds_keep_prior_dma_owned_on_partial_failure() {
    let banks = crate::cache::TLRemoteReaderCacheBankCount as u32;
    let mut f = Fixture::new(banks as usize * protocol::TLRangeDepth as usize * 32 + 2 * FRAME);
    let mut context = f.context();
    let id = 0xabcdef0123456789u64;
    // SAFETY: stable disjoint slab/record storage, fixture owns all simulated DMA.
    unsafe {
        assert_eq!(
            post_receives(&context, id, u64::MAX, banks - 1, 0, &[32; 3]),
            0
        );
        f.state(|m| {
            for (i, p) in m.posts.iter().enumerate() {
                assert!(!p.send && p.length == 32);
                assert_eq!(
                    p.bytes,
                    context
                        .slab
                        .add(((banks as usize - 1) * protocol::TLRangeDepth as usize + i) * 32)
                );
                assert_eq!(p.id, id.wrapping_shl(32) ^ u64::MAX.wrapping_add(i as u64));
            }
        });
        f.reset(Mock {
            fail_post: 2,
            ..Mock::default()
        });
        assert_eq!(post_receives(&context, id, 4, 0, 0, &[32; 3]), libc::ENOMEM);
        assert_eq!(f.state(|m| m.posts.len()), 2);
        f.reset(Mock::default());
        assert_eq!(post_receives(&context, id, 0, 0, 0, &[32; 4]), libc::EINVAL);
        assert_eq!(
            post_receives(&context, id, 0, banks, 0, &[32]),
            libc::EINVAL
        );
        assert_eq!(post_receives(&context, id, 0, u32::MAX, 0, &[]), 0);
        // A bank's later slots, one message at a time; never past its last.
        assert_eq!(post_receives(&context, id, 7, 1, 2, &[32]), 0);
        f.state(|m| {
            let p = m.posts[0];
            let slot = protocol::TLRangeDepth as usize + 2;
            assert_eq!(p.bytes, context.slab.add(slot * 32));
            assert_eq!(p.id, id.wrapping_shl(32) ^ 7);
        });
        f.reset(Mock::default());
        assert_eq!(post_receives(&context, id, 7, 1, 2, &[32; 2]), libc::EINVAL);
        assert_eq!(post_receives(&context, id, 7, 1, 3, &[32]), libc::EINVAL);
        assert_eq!(
            post_send(&context, protocol::TLShareWriteSendSlots as u32, id, 0, 32),
            libc::EINVAL
        );
        assert!(f.state(|m| m.posts.is_empty()));
        assert_eq!(
            post_send(
                &context,
                protocol::TLShareWriteSendSlots as u32 - 1,
                id,
                7,
                32
            ),
            0
        );
        f.state(|m| {
            let p = m.posts[0];
            assert!(p.send);
            assert_eq!(
                p.bytes,
                context
                    .slab
                    .add((protocol::TLShareWriteSendSlots as usize - 1) * 32)
            );
            assert_eq!((p.id, p.length), (id.wrapping_shl(32) ^ 7, 32));
        });
        // A message is at least a byte and at most a slot.
        for length in [0, 33] {
            assert_eq!(post_send(&context, 0, id, 0, length), libc::EINVAL);
        }
        assert_eq!(f.state(|m| m.posts.len()), 1);
        f.reset(Mock::default());
        context.data = 31;
        assert_eq!(post_receives(&context, id, 0, 0, 0, &[32]), libc::EINVAL);
        assert_eq!(post_send(&context, 0, id, 0, 32), libc::EINVAL);
        context.data = f.slab.len() - FRAME;
        assert_eq!(post_downlink(&context), libc::EINVAL);
        context.data = f.slab.len() + 1;
        assert_eq!(post_send(&context, 0, id, 0, 32), libc::EINVAL);
        context.data = 32;
        context.slab = ptr::null_mut();
        assert_eq!(post_send(&context, 0, id, 0, 32), libc::EINVAL);
        assert_eq!(post_downlink(&context), libc::EINVAL);
        assert!(f.state(|m| m.posts.is_empty()));
    }
}
#[test]
fn compact_receive_posts_match_frames_without_changing_registered_stride() {
    let slot = protocol::TLShareSlotBytes as usize;
    let mut f = Fixture::new(6 * slot + 2 * FRAME);
    let mut context = f.context();
    context.slot = slot as u32;
    let id = 73_u64;
    // Independent wire sizes: a 64-byte header plus 1 B, 4 KiB, 16 KiB and
    // 1 MiB.
    for length in [65, 4160, 16448, 1048640] {
        f.reset(Mock::default());
        assert_eq!(
            // SAFETY: live registered fixture; no real DMA borrows the slot.
            unsafe { post_receives(&context, id, 11, 1, 0, &[length]) },
            0
        );
        f.state(|m| {
            assert_eq!(m.posts.len(), 1);
            let p = m.posts[0];
            assert!(!p.send);
            assert_eq!(p.length, length);
            assert_eq!(p.bytes as usize, context.slab as usize + 3 * slot);
            assert_eq!(p.id, id << 32 ^ 11);
        });
    }
    f.reset(Mock::default());
    let lengths = [1048640, 1048640, 81];
    assert_eq!(
        // SAFETY: second bank remains wholly inside the registered data region.
        unsafe { post_receives(&context, id, 12, 1, 0, &lengths) },
        0
    );
    f.state(|m| {
        for (index, p) in m.posts.iter().enumerate() {
            assert_eq!(p.length, lengths[index]);
            assert_eq!(p.bytes as usize, context.slab as usize + (3 + index) * slot);
        }
    });
    f.reset(Mock::default());
    // Validate all requested lengths before posting the first receive.
    for invalid in [0, context.slot + 1] {
        assert_eq!(
            // SAFETY: live fixture; malformed sizes must not reach the provider.
            unsafe { post_receives(&context, id, 0, 0, 0, &[65, invalid]) },
            libc::EINVAL
        );
        assert!(f.state(|m| m.posts.is_empty()));
    }
    // Synthetic receives still request the entire registered slot; a write
    // message goes at its own length, inside its slot.
    // SAFETY: live first bank, no outstanding real DMA.
    unsafe {
        assert_eq!(post_receives(&context, id, 0, 0, 0, &[context.slot]), 0);
        assert_eq!(post_send(&context, 1, id, 0, 16448), 0);
    }
    f.state(|m| {
        assert_eq!(m.posts[0].length, context.slot);
        assert_eq!(
            (m.posts[1].length, m.posts[1].bytes as usize),
            (16448, context.slab as usize + slot)
        );
    });
}
/// A wait reads its group's post from the lane's log, through any context
/// of the lane: a successor's group is posted in one turn and waited for in
/// the next.
#[test]
fn a_receive_wait_learns_when_its_group_was_posted() {
    let mut f = Fixture::new(protocol::TLRangeDepth as usize * 32 + 2 * FRAME);
    let posts = Posts::default();
    let id = 41_u64;
    let before = Instant::now();
    {
        let mut context = f.context();
        context.posts = &raw const posts;
        // SAFETY: live registered fixture; no real DMA borrows the slots.
        assert_eq!(unsafe { post_receives(&context, id, 0, 0, 0, &[32; 3]) }, 0);
    }
    let after = Instant::now();
    let mut context = f.context();
    context.posts = &raw const posts;
    f.reset(Mock {
        found: 3,
        records: std::array::from_fn(|i| record(ibv::IBV_WC_RECV, 32, id << 32 ^ i as u64)),
        ..Mock::default()
    });
    let mut progress = ReceiveProgress::default();
    // SAFETY: this fixture polls only; context/SDK output storage stay live.
    let error =
        unsafe { poll_receive_progress(&context, id, 0, &[32; 3], &mut progress, true, 3, false) };
    assert_eq!(error, 0);
    assert!(
        progress
            .posted
            .is_some_and(|at| before <= at && at <= after)
    );
    // A lane without a log, or another request, learns nothing.
    for (log, request) in [(ptr::null(), id), (&raw const posts, id + 1)] {
        context.posts = log;
        f.reset(Mock {
            found: 3,
            records: std::array::from_fn(|i| {
                record(ibv::IBV_WC_RECV, 32, request << 32 ^ i as u64)
            }),
            ..Mock::default()
        });
        let mut progress = ReceiveProgress::default();
        // SAFETY: as above.
        let error = unsafe {
            poll_receive_progress(
                &context,
                request,
                0,
                &[32; 3],
                &mut progress,
                true,
                3,
                false,
            )
        };
        assert_eq!(error, 0);
        assert_eq!(progress.posted, None);
    }
}
#[test]
fn completions_enforce_counts_fields_deadlines_and_control_precedence() {
    let mut f = Fixture::new(0);
    let context = f.context();
    f.reset(Mock {
        found: 3,
        records: std::array::from_fn(|i| record(ibv::IBV_WC_RECV, 32, i as u64)),
        ..Mock::default()
    });
    // SAFETY: this fixture polls only; context/SDK output storage stay live.
    unsafe {
        assert_eq!(poll_receives(&context, 0, 0, &[32; 3]), 0);
        f.state(|m| assert!(m.polls == 1 && m.last_limit == 3));
        // A poll takes no more than the group's receives: a later group's
        // completion stays in the CQ.
        f.state(|m| m.capped = true);
        assert_eq!(poll_receives(&context, 0, 0, &[32; 2]), 0);
        f.state(|m| assert_eq!(m.last_limit, 2));
        // A provider that reports more than the limit fails the poll.
        f.state(|m| m.capped = false);
        assert_eq!(poll_receives(&context, 0, 0, &[32; 2]), libc::EIO);
        assert_eq!(poll_receives(&context, 0, 0, &[32; 4]), libc::EINVAL);
        for fault in 0..3 {
            let mut r = record(ibv::IBV_WC_RECV, 32, 0);
            match fault {
                0 => r.status = ibv::IBV_WC_WR_FLUSH_ERR,
                1 => r.opcode = ibv::IBV_WC_SEND,
                _ => r.length -= 1,
            }
            f.reset(Mock {
                found: 1,
                records: [r; 3],
                ..Mock::default()
            });
            assert_eq!(poll_receives(&context, 0, 0, &[32; 1]), libc::EIO);
        }
        f.reset(Mock {
            found: 3,
            records: [record(ibv::IBV_WC_SEND, 0, 0); 3],
            ..Mock::default()
        });
        assert_eq!(poll_send(&context, 3), 3);
        assert_eq!(f.state(|m| m.last_limit), 3);
        assert_eq!(poll_send(&context, 2), -1);
        let polls = f.state(|m| m.polls);
        assert_eq!(poll_send(&context, 0), -1);
        assert_eq!(poll_send(&context, 4), -1);
        assert_eq!(f.state(|m| m.polls), polls);
        f.state(|m| {
            m.found = 1;
            m.records[0].opcode = ibv::IBV_WC_RECV;
        });
        assert_eq!(poll_send(&context, 1), -1);
        f.state(|m| m.records[0].status = ibv::IBV_WC_WR_FLUSH_ERR);
        assert_eq!(poll_send(&context, 1), -1);
        for operation in 0..2 {
            f.reset(Mock {
                later: TIMEOUT,
                ..Mock::default()
            });
            let result = match operation {
                0 => poll_receives(&context, 0, 0, &[32; 1]),
                _ => poll_send(&context, 1),
            };
            assert_eq!(result, if operation == 0 { libc::EIO } else { -1 });
            // The deadline is checked before the control.
            f.state(|m| assert!(m.polls == 1024 && m.clocks == 2 && m.probes == 0));
        }
        f.stop.store(true, Ordering::Release);
        f.reset(Mock::default());
        assert_eq!(poll_send(&context, 1), -1);
        f.state(|m| assert!(m.polls == 1024 && m.clocks == 1 && m.probes == 0));
        f.stop.store(false, Ordering::Release);
        f.state(|m| m.found = -1);
        assert_eq!(poll_send(&context, 1), -1);
        assert_eq!(poll_receives(&context, 0, 0, &[32; 1]), libc::EIO);
    }
}
#[test]
fn read_completions_require_exact_request_lengths_before_slot_access() {
    // No slab is readable: this boundary validates SDK records only. Header
    // parsing and payload/CRC reads belong to the later client-read verifier.
    let mut f = Fixture::new(0);
    let mut context = f.context();
    context.slot = protocol::TLShareSlotBytes as u32;
    let id = 0x12345678abcdef90u64;
    let sequence = 12;
    let work_id = id.wrapping_shl(32) ^ sequence;
    for payload in [1, 4096, 16384, protocol::TLSharePayloadBytes as u32] {
        let length = size_of::<protocol::TLShareDataHeader>() as u32 + payload;
        for actual in [0, 63, 64, length - 1, length, length + 1, context.slot] {
            f.reset(Mock {
                found: 1,
                records: [record(ibv::IBV_WC_RECV, actual, work_id); 3],
                ..Mock::default()
            });
            assert_eq!(
                // SAFETY: callback initializes WC storage; no payload is accessible.
                unsafe { poll_receives(&context, id, sequence, &[length]) },
                if actual == length { 0 } else { libc::EIO }
            );
        }
    }
    let lengths = [
        size_of::<protocol::TLShareDataHeader>() as u32 + protocol::TLSharePayloadBytes as u32,
        size_of::<protocol::TLShareDataHeader>() as u32 + protocol::TLSharePayloadBytes as u32,
        size_of::<protocol::TLShareDataHeader>() as u32 + 17,
    ];
    for fault in 0..5 {
        let mut records = std::array::from_fn(|i| {
            let index = 2 - i; // CQ order must not select the final-frame length.
            record(
                ibv::IBV_WC_RECV,
                lengths[index],
                id.wrapping_shl(32) ^ (sequence + index as u64),
            )
        });
        match fault {
            1 => records[0].id = records[1].id,
            2 => records[0].id ^= 1 << 48,
            3 => records[0].length = lengths[1],
            4 => records[0].status = ibv::IBV_WC_WR_FLUSH_ERR,
            _ => (),
        }
        f.reset(Mock {
            found: 3,
            records,
            ..Mock::default()
        });
        assert_eq!(
            // SAFETY: only successful WC records initialize id/opcode/length.
            unsafe { poll_receives(&context, id, sequence, &lengths) },
            if fault == 0 { 0 } else { libc::EIO }
        );
    }
    // A synthetic receive keeps its full-slot contract rather than accepting
    // product read lengths. Invalid expected sizes cannot cause a CQ or
    // payload read.
    f.reset(Mock {
        found: 1,
        records: [record(ibv::IBV_WC_RECV, context.slot, work_id); 3],
        ..Mock::default()
    });
    // SAFETY: same live fixture, no registered-memory access.
    unsafe {
        assert_eq!(poll_receives(&context, id, sequence, &[context.slot]), 0);
        f.state(|m| m.records[0].length = size_of::<protocol::TLShareDataHeader>() as u32 + 4096);
        assert_eq!(
            poll_receives(&context, id, sequence, &[context.slot]),
            libc::EIO
        );
        let polls = f.state(|m| m.polls);
        assert_eq!(poll_receives(&context, id, sequence, &[0]), libc::EINVAL);
        assert_eq!(
            poll_receives(&context, id, sequence, &[context.slot + 1]),
            libc::EINVAL
        );
        assert_eq!(f.state(|m| m.polls), polls);
    }
}
#[test]
fn uplink_frames_and_proof_preserve_integrity_and_unwritten_outputs() {
    let mut f = Fixture::new(64 + 2 * FRAME);
    let mut context = f.context();
    context.data = 64;
    let uplink = protocol::TLShareUplinkWorkID as u64;
    let frame: [u8; FRAME] = std::array::from_fn(|i| (i * 7 + 3) as u8);
    // SAFETY: the stack frame is disjoint from the live registered slab; polls
    // initialize only successful SDK fields.
    unsafe {
        f.reset(Mock {
            found: 1,
            records: [record(ibv::IBV_WC_SEND, 0, uplink); 3],
            ..Mock::default()
        });
        assert_eq!(send_uplink(&context, &frame), 0);
        f.state(|m| {
            assert_eq!(m.posts.len(), 1);
            let p = m.posts[0];
            assert!(p.send && p.id == uplink);
            assert_eq!(p.bytes, context.slab.add(64));
            assert_eq!(p.length as usize, FRAME);
        });
        assert_eq!(&f.slab[64..64 + FRAME], &frame[..]);
        assert!(f.slab[64 + FRAME..].iter().all(|&b| b == 0xa5));
        // The completion must be that SEND: status, opcode and work ID.
        for fault in 0..3 {
            let mut r = record(ibv::IBV_WC_SEND, 0, uplink);
            match fault {
                0 => r.status = ibv::IBV_WC_WR_FLUSH_ERR,
                1 => r.opcode = ibv::IBV_WC_RECV,
                _ => r.id ^= 1,
            }
            f.reset(Mock {
                found: 1,
                records: [r; 3],
                ..Mock::default()
            });
            assert_eq!(send_uplink(&context, &frame), libc::EIO);
        }
        f.reset(Mock {
            fail_post: 1,
            ..Mock::default()
        });
        assert_eq!(send_uplink(&context, &frame), libc::ENOMEM);
        assert_eq!(f.state(|m| m.polls), 0);
        // The frame needs the whole control frame after the data banks.
        for (data, bytes) in [(0, f.slab.len()), (64, 64 + FRAME - 1)] {
            let short = Context {
                data,
                slab_bytes: bytes,
                posts: std::ptr::null(),
                ..context
            };
            f.reset(Mock::default());
            assert_eq!(send_uplink(&short, &frame), libc::EINVAL);
            assert!(f.state(|m| m.posts.is_empty()));
        }
        let id = 0x8765432112345678u64;
        for fault in 0..5 {
            let mut r = record(ibv::IBV_WC_RECV, protocol::TLRangeFrameBytes as u32, id);
            match fault {
                0 => r.status = ibv::IBV_WC_WR_FLUSH_ERR,
                1 => r.opcode = ibv::IBV_WC_SEND,
                2 => r.id += 1,
                3 => r.length -= 1,
                _ => (),
            }
            f.reset(Mock {
                found: 1,
                records: [r; 3],
                ..Mock::default()
            });
            assert_eq!(
                wait_proof(&context, context.receive, ibv::IBV_WC_RECV, id, 10.0),
                if fault == 4 { 0 } else { libc::EPROTO }
            );
        }
        f.reset(Mock {
            found: 1,
            empty_polls: 1,
            records: [record(ibv::IBV_WC_SEND, 0, id); 3],
            ..Mock::default()
        });
        assert_eq!(
            wait_proof(&context, context.send, ibv::IBV_WC_SEND, id, 10.0),
            0
        );
        f.state(|m| assert!(m.polls == 2 && m.pauses == 1 && m.probes == 2));
        f.reset(Mock {
            check_error: libc::ECONNRESET,
            ..Mock::default()
        });
        assert_eq!(
            wait_proof(&context, context.send, ibv::IBV_WC_SEND, id, 10.0),
            libc::ECONNRESET
        );
        assert_eq!(f.state(|m| m.polls), 0);
        f.reset(Mock {
            found: -1,
            ..Mock::default()
        });
        assert_eq!(
            wait_proof(&context, context.send, ibv::IBV_WC_SEND, id, 10.0),
            libc::EIO
        );
        f.reset(Mock {
            later: 10.0,
            ..Mock::default()
        });
        assert_eq!(
            wait_proof(&context, context.send, ibv::IBV_WC_SEND, id, 10.0),
            libc::ETIMEDOUT
        );
        f.state(|m| assert!(m.polls == 1 && m.pauses == 1));
        f.stop.store(true, Ordering::Release);
        f.reset(Mock::default());
        assert_eq!(
            wait_proof(&context, context.send, ibv::IBV_WC_SEND, id, 10.0),
            libc::ECANCELED
        );
        f.state(|m| assert!(m.polls == 0 && m.clocks == 0 && m.probes == 0));
    }
}

#[test]
fn uplink_waits_end_with_the_control_channel() {
    let mut f = Fixture::new(64 + 2 * FRAME);
    let mut context = f.context();
    context.data = 64;
    let frame = [0u8; FRAME];
    let uplink = protocol::TLShareUplinkWorkID as u64;
    let downlink = protocol::TLShareDownlinkWorkID as u64;
    // Each waiting path: a batch or read group, an uplink SEND, write data
    // SENDs and the downlink receive. poll_send reports every failure as -1;
    // its closed channel is still transport loss.
    let wait = |context: &Context, path: usize| {
        // SAFETY: the fixture owns both CQs, the slab and the control.
        unsafe {
            match path {
                0 => poll_receive_progress(
                    context,
                    0,
                    0,
                    &[32; 3],
                    &mut ReceiveProgress::default(),
                    true,
                    3,
                    false,
                ),
                1 => send_uplink(context, &frame),
                2 => match poll_send(context, 1) {
                    1 => 0,
                    _ => -1,
                },
                _ => poll_downlink(context, &mut [0; FRAME]),
            }
        }
    };
    let failed = |path: usize, code: c_int| if path == 2 { -1 } else { code };
    for path in 0..4 {
        // The completions that end each wait.
        let (found, records) = match path {
            0 => (
                3,
                std::array::from_fn(|i| record(ibv::IBV_WC_RECV, 32, i as u64)),
            ),
            1 => (1, [record(ibv::IBV_WC_SEND, 0, uplink); 3]),
            2 => (1, [record(ibv::IBV_WC_SEND, 0, 7); 3]),
            _ => (1, [record(ibv::IBV_WC_RECV, FRAME as u32, downlink); 3]),
        };
        // An open, quiet channel is checked once per 1024 empty polls.
        f.reset(Mock {
            empty_polls: 2048,
            found,
            records,
            ..Mock::default()
        });
        assert_eq!(wait(&context, path), 0);
        f.state(|m| assert_eq!((m.polls, m.probes), (2049, 2)));
        // Unread control bytes: no uplink transaction expects a TLS reply.
        f.reset(Mock {
            pending: true,
            ..Mock::default()
        });
        assert_eq!(wait(&context, path), failed(path, libc::EPROTO));
        f.state(|m| assert_eq!((m.polls, m.probes), (1024, 1)));
        assert!(!f.control.transport_failed());
        // A protocol error leaves the lane's fence to its session's failure.
        assert!(!f.fenced());
        // A completion found by the one poll after EOF still wins: a refusal
        // that ends the lane lands before its EOF.
        f.reset(Mock {
            hangup: true,
            empty_polls: 1024,
            found,
            records,
            ..Mock::default()
        });
        assert_eq!(wait(&context, path), 0);
        f.state(|m| assert_eq!((m.polls, m.probes), (1025, 1)));
        assert!(!f.control.transport_failed());
        // Otherwise EOF fails the wait at once as transport loss, well before
        // the CQ deadline.
        f.reset(Mock {
            hangup: true,
            ..Mock::default()
        });
        assert_eq!(wait(&context, path), failed(path, libc::ECONNRESET));
        f.state(|m| assert_eq!((m.polls, m.probes, m.clocks), (1025, 1, 2)));
        assert!(f.control.transport_failed());
        // The lane's control ended: the lane is fenced at once.
        assert!(f.fenced());
        f.control = crate::control::create(control_hooks::open(CONTROL_IO)).unwrap();
        context = f.context();
        context.data = 64;
    }
    // Early progress, one bounded poll, never probes the control.
    f.reset(Mock {
        hangup: true,
        later: TIMEOUT,
        ..Mock::default()
    });
    // SAFETY: as above.
    unsafe {
        assert_eq!(
            poll_receive_progress(
                &context,
                0,
                0,
                &[32; 3],
                &mut ReceiveProgress::default(),
                false,
                3,
                false
            ),
            0
        );
    }
    f.state(|m| assert_eq!(m.probes, 0));
}

/// A control that answers the route proof's one read with a valid challenge
/// between the client GID 0x11… and the server GID 0x22….
fn challenge(bytes: *mut u8, count: usize, writing: bool, _: bool) -> Result<usize, c_int> {
    assert!(
        !writing && count == 80,
        "the proof reads its challenge first"
    );
    let mut record = [0u8; 80];
    record[0..4].copy_from_slice(&(protocol::TLShareRDMAProofMagic as u32).to_be_bytes());
    record[4..8].copy_from_slice(&(protocol::TLShareRDMAProofVersion as u32).to_be_bytes());
    record[8..12].copy_from_slice(&(protocol::TLShareRDMAProofChallenge as u32).to_be_bytes());
    record[16..48].fill(0x63);
    record[48..64].fill(0x11);
    record[64..80].fill(0x22);
    // SAFETY: the control lends `count` writable bytes for the call.
    unsafe { ptr::copy_nonoverlapping(record.as_ptr(), bytes, count) };
    Ok(count)
}
/// The challenge is ready for the proof's timed read.
fn challenge_ready(writing: bool, _: c_int) -> Result<(c_int, c_int), c_int> {
    assert!(!writing, "the proof writes nothing before its posts");
    Ok((1, c_int::from(libc::POLLIN)))
}
const CHALLENGE_IO: Peer = Peer {
    transfer: challenge,
    poll: challenge_ready,
    duplicate,
};
#[test]
fn route_proof_refuses_a_slab_short_of_its_two_frames() {
    let (client, server) = ([0x11; 16], [0x22; 16]);
    for bytes in [2 * FRAME - 1, 2 * FRAME] {
        let mut f = Fixture::new(bytes);
        f.control = crate::control::create(control_hooks::open(CHALLENGE_IO)).unwrap();
        // The proof's completions never come: its wait ends at the deadline.
        f.reset(Mock {
            later: 2.0 * TIMEOUT,
            ..Mock::default()
        });
        let context = f.context();
        // SAFETY: the fixture's live control, slab and queue pair, and two
        // complete GIDs, for the call.
        let outcome =
            unsafe { crate::endpoint::prove(&context, client.as_ptr(), server.as_ptr(), TIMEOUT) };
        if bytes < 2 * FRAME {
            // Refused before anything is posted.
            assert_eq!(outcome.error, libc::EINVAL);
            // SAFETY: a failure's static terminated text.
            let message = unsafe { std::ffi::CStr::from_ptr(outcome.message) };
            assert_eq!(message, c"invalid RDMA proof frame storage");
            assert!(f.state(|m| m.posts.is_empty()));
        } else {
            // The receive frame follows the send frame, and both are posted.
            assert_eq!(outcome.error, libc::ETIMEDOUT);
            f.state(|m| {
                assert_eq!(m.posts.len(), 2);
                assert!(!m.posts[0].send && m.posts[0].bytes == context.slab.wrapping_add(FRAME));
                assert!(m.posts[1].send && m.posts[1].bytes == context.slab);
            });
        }
    }
}

#[test]
fn downlink_receive_is_exact_and_live() {
    let mut f = Fixture::new(64 + 2 * FRAME);
    let mut context = f.context();
    context.data = 64;
    let id = protocol::TLShareDownlinkWorkID as u64;
    let r = 64 + FRAME;
    // SAFETY: the fixture owns the CQs and the slab; polls initialize only
    // successful SDK fields, and no real DMA borrows R.
    unsafe {
        assert_eq!(post_downlink(&context), 0);
        f.state(|m| {
            assert_eq!(m.posts.len(), 1);
            let p = m.posts[0];
            assert!(!p.send && p.id == id && p.length as usize == FRAME);
            assert_eq!(p.bytes, context.slab.add(r));
        });
        // R is zeroed before it is lent; the uplink frame before it is not touched.
        assert!(f.slab[..r].iter().all(|&b| b == 0xa5));
        assert!(f.slab[r..].iter().all(|&b| b == 0));
        let frame: [u8; FRAME] = std::array::from_fn(|i| (i * 5 + 1) as u8);
        f.slab[r..].copy_from_slice(&frame);
        for fault in 0..5 {
            let mut record = record(ibv::IBV_WC_RECV, FRAME as u32, id);
            match fault {
                0 => record.status = ibv::IBV_WC_WR_FLUSH_ERR,
                1 => record.opcode = ibv::IBV_WC_SEND,
                2 => record.id = protocol::TLShareUplinkWorkID as u64,
                3 => record.length -= 1,
                _ => (),
            }
            f.reset(Mock {
                found: 1,
                records: [record; 3],
                ..Mock::default()
            });
            let mut out = [0xa5u8; FRAME];
            assert_eq!(
                poll_downlink(&context, &mut out),
                if fault == 4 { 0 } else { libc::EIO }
            );
            if fault == 4 {
                assert_eq!(out, frame);
            } else {
                assert!(out.iter().all(|&b| b == 0xa5));
            }
        }
        f.reset(Mock {
            later: TIMEOUT,
            ..Mock::default()
        });
        assert_eq!(poll_downlink(&context, &mut [0; FRAME]), libc::EIO);
        f.state(|m| assert!(m.polls == 1024 && m.probes == 0));
        f.reset(Mock {
            fail_post: 1,
            ..Mock::default()
        });
        assert_eq!(post_downlink(&context), libc::ENOMEM);
        // R is the whole second control frame after the data.
        context.slab_bytes -= 1;
        f.reset(Mock::default());
        assert_eq!(post_downlink(&context), libc::EINVAL);
        assert_eq!(poll_downlink(&context, &mut [0; FRAME]), libc::EINVAL);
        f.state(|m| assert!(m.posts.is_empty() && m.polls == 0));
    }
}

#[test]
fn receive_progress_is_one_poll_and_preserves_partial_out_of_order_ownership() {
    let mut f = Fixture::new(0);
    let context = f.context();
    let id = 73u64;
    let mut progress = ReceiveProgress::default();
    let lengths = [32, 24, 17];
    // SAFETY: private CQ fixture initializes only its returned SDK records.
    unsafe {
        assert_eq!(
            poll_receive_progress(&context, id, 4, &lengths, &mut progress, false, 3, false),
            0
        );
        assert_eq!(progress.completed, 0);
        f.state(|m| {
            assert_eq!(m.polls, 1);
            m.found = 1;
            m.records[0] = record(ibv::IBV_WC_RECV, 17, id << 32 ^ 6);
        });
        assert_eq!(
            poll_receive_progress(&context, id, 4, &lengths, &mut progress, false, 3, false),
            0
        );
        assert_eq!(progress.seen, [false, false, true]);
        f.state(|m| {
            assert_eq!(m.polls, 2);
            m.records[0] = record(ibv::IBV_WC_RECV, 32, id << 32 ^ 4);
        });
        assert_eq!(
            poll_receive_progress(&context, id, 4, &lengths, &mut progress, false, 3, false),
            0
        );
        assert_eq!(progress.seen, [true, false, true]);
        f.state(|m| {
            assert_eq!(m.polls, 3);
            m.records[0] = record(ibv::IBV_WC_RECV, 24, id << 32 ^ 5);
        });
        assert_eq!(
            poll_receive_progress(&context, id, 4, &lengths, &mut progress, true, 3, false),
            0
        );
        assert_eq!(progress.completed, 3);
        f.state(|m| assert_eq!((m.polls, m.pauses), (4, 0)));
    }
}

#[test]
fn waiting_progress_returns_once_the_first_receives_landed() {
    let mut f = Fixture::new(0);
    let context = f.context();
    let id = 73u64;
    let lengths = [32, 24, 17];
    let mut progress = ReceiveProgress::default();
    // SAFETY: private CQ fixture initializes only its returned SDK records.
    unsafe {
        // Frame 1 lands first.
        f.state(|m| {
            m.found = 1;
            m.records[0] = record(ibv::IBV_WC_RECV, 24, id << 32 ^ 5);
        });
        assert_eq!(
            poll_receive_progress(&context, id, 4, &lengths, &mut progress, false, 3, false),
            0
        );
        assert_eq!(progress.seen, [false, true, false]);
        f.state(|m| m.records[0] = record(ibv::IBV_WC_RECV, 32, id << 32 ^ 4));
        assert_eq!(
            poll_receive_progress(&context, id, 4, &lengths, &mut progress, true, 1, false),
            0
        );
        // A wait for frame 0 returns once it landed, frame 2 still to come.
        assert_eq!(
            (progress.seen, progress.completed),
            ([true, true, false], 2)
        );
        // Frames 0 and 1 have landed: waiting for them polls no more.
        let polls = f.state(|m| m.polls);
        assert_eq!(polls, 2);
        assert_eq!(
            poll_receive_progress(&context, id, 4, &lengths, &mut progress, true, 2, false),
            0
        );
        f.state(|m| assert_eq!(m.polls, polls));
        // The next group's first frame waits behind frame 2 in the CQ: the
        // poll asks for frame 2 alone and leaves it there.
        f.state(|m| {
            m.found = 2;
            m.capped = true;
            m.records[0] = record(ibv::IBV_WC_RECV, 17, id << 32 ^ 6);
            m.records[1] = record(ibv::IBV_WC_RECV, 32, id << 32 ^ 7);
        });
        assert_eq!(
            poll_receive_progress(&context, id, 4, &lengths, &mut progress, true, 3, false),
            0
        );
        assert_eq!(progress.completed, 3);
        f.state(|m| assert_eq!(m.last_limit, 1));
        // `until` names one to all of the group's receives.
        for until in [0, 4] {
            assert_eq!(
                poll_receive_progress(
                    &context,
                    id,
                    4,
                    &lengths,
                    &mut ReceiveProgress::default(),
                    true,
                    until,
                    false
                ),
                libc::EINVAL
            );
        }
    }
}

#[test]
fn receive_progress_rejects_duplicate_invalid_and_cancelled_partial_completions() {
    for fault in 0..5 {
        let mut f = Fixture::new(0);
        let context = f.context();
        let mut progress = ReceiveProgress::default();
        f.state(|m| {
            m.found = 1;
            m.records[0] = record(ibv::IBV_WC_RECV, 32, 2);
        });
        // SAFETY: fixture owns CQ and all stack progress for both calls.
        unsafe {
            assert_eq!(
                poll_receive_progress(&context, 0, 0, &[32; 3], &mut progress, false, 3, false),
                0
            );
            assert_eq!(progress.seen, [false, false, true]);
            f.state(|m| match fault {
                0 => (), // repeat the already consumed ID
                1 => m.records[0].id = 3,
                2 => {
                    m.records[0].id = 0;
                    m.records[0].length = 31;
                }
                3 => m.records[0].status = ibv::IBV_WC_WR_FLUSH_ERR,
                _ => f.stop.store(true, Ordering::Release),
            });
            assert_eq!(
                poll_receive_progress(&context, 0, 0, &[32; 3], &mut progress, false, 3, false),
                libc::EIO
            );
            assert_eq!(progress.completed, 1);
            f.state(|m| assert_eq!(m.polls, if fault >= 4 { 1 } else { 2 }));
        }
    }
}

#[test]
fn early_partial_progress_does_not_spend_post_response_receive_timeout() {
    let mut f = Fixture::new(0);
    let context = f.context();
    let mut progress = ReceiveProgress::default();
    f.state(|m| {
        m.found = 1;
        m.records[0] = record(ibv::IBV_WC_RECV, 32, 2);
    });
    // SAFETY: fixture owns CQ records and progress across the simulated response
    // delay; no real sleeping or native transport is involved.
    unsafe {
        assert_eq!(
            poll_receive_progress(&context, 0, 0, &[32; 3], &mut progress, false, 3, false),
            0
        );
        assert_eq!(progress.seen, [false, false, true]);
        assert!(progress.deadline.is_none());
        f.state(|m| {
            assert_eq!(
                m.clocks, 0,
                "early progress must not read the deadline clock"
            );
            // A valid fragmented control response can cumulatively take more
            // than the per-read socket timeout before CQ waiting starts.
            m.clocks = 1;
            m.later = TIMEOUT + 11.0;
            m.found = 0;
        });
        assert_eq!(
            poll_receive_progress(&context, 0, 0, &[32; 3], &mut progress, false, 3, false),
            0
        );
        assert!(progress.deadline.is_none());
        f.state(|m| {
            assert_eq!(m.clocks, 1);
            m.found = 2;
            m.records[0] = record(ibv::IBV_WC_RECV, 32, 1);
            m.records[1] = record(ibv::IBV_WC_RECV, 32, 0);
        });
        assert_eq!(
            poll_receive_progress(&context, 0, 0, &[32; 3], &mut progress, true, 3, false),
            0
        );
        assert_eq!(progress.completed, 3);
        assert_eq!(progress.deadline, Some(2.0 * TIMEOUT + 11.0));
        f.state(|m| assert_eq!(m.polls, 3));
    }
}

/// What the raw provider below received: each post as (send, queue pair,
/// address, length, key, work ID), and each poll as (queue, limit).
#[derive(Default)]
struct Provider {
    posts: Vec<(bool, *mut ibv::ibv_qp, *mut u8, u32, u32, u64)>,
    polls: Vec<(*mut ibv::ibv_cq, c_int)>,
    result: c_int,
    found: c_int,
}
thread_local! {static PROVIDER: RefCell<Provider> = RefCell::new(Provider::default());}
unsafe extern "C" fn raw_send(
    qp: *mut ibv::ibv_qp,
    wr: *mut ibv::ibv_send_wr,
    bad: *mut *mut ibv::ibv_send_wr,
) -> c_int {
    // SAFETY: the request and bad-request output a post hands its provider.
    let (bytes, length, key, id) = unsafe {
        assert!((*bad).is_null(), "bad_wr starts null");
        fake::send_of(wr)
    };
    PROVIDER.with_borrow_mut(|p| {
        p.posts.push((true, qp, bytes, length, key, id));
        p.result
    })
}
unsafe extern "C" fn raw_receive(
    qp: *mut ibv::ibv_qp,
    wr: *mut ibv::ibv_recv_wr,
    bad: *mut *mut ibv::ibv_recv_wr,
) -> c_int {
    // SAFETY: as above.
    let (bytes, length, key, id) = unsafe {
        assert!((*bad).is_null(), "bad_wr starts null");
        fake::receive_of(wr)
    };
    PROVIDER.with_borrow_mut(|p| {
        p.posts.push((false, qp, bytes, length, key, id));
        p.result
    })
}
unsafe extern "C" fn raw_poll(cq: *mut ibv::ibv_cq, limit: c_int, _: *mut ibv::ibv_wc) -> c_int {
    PROVIDER.with_borrow_mut(|p| {
        p.polls.push((cq, limit));
        p.found
    })
}

/// A client lane's post is one unchained work request on its RDMA owner's
/// queue pair: a signaled SEND, or a receive, of the range under the memory
/// region's key, which each call reads from the view. The provider's result
/// returns as it is, positive or negative. A poll hands the provider the lane's own CQ,
/// its limit and the stack records, and a count above the limit fails it.
#[test]
fn client_posts_and_polls_reach_the_owners_queue_pair_unchanged() {
    let mut device = Device::new(raw_send, raw_receive, raw_poll, 0x77);
    let mut slab = vec![0_u8; 3 * 32 + 2 * FRAME];
    let mut view = device.view(slab.as_mut_ptr(), slab.len(), 3 * 32);
    let stop = AtomicBool::new(false);
    let context = Context {
        native: ptr::from_mut(&mut view).cast(),
        send: (&raw mut device.send).cast(),
        receive: (&raw mut device.receive).cast(),
        slab: slab.as_mut_ptr(),
        data: 3 * 32,
        slab_bytes: slab.len(),
        slot: 32,
        depth: 3,
        stop: &stop,
        control: ptr::null(),
        fence: &raw const device.fence,
        posts: std::ptr::null(),
    };
    let qp = &raw mut device.qp;
    // SAFETY: the device, view and slab outlive every call; the provider
    // retains nothing.
    unsafe {
        assert_eq!(post_receives(&context, 5, 9, 0, 0, &[32, 17]), 0);
        assert_eq!(post_send(&context, 1, 5, 9, 24), 0);
        device.mr.lkey = 0x78;
        assert_eq!(post_downlink(&context), 0);
        PROVIDER.with_borrow(|p| {
            let base = slab.as_mut_ptr();
            assert_eq!(
                p.posts,
                [
                    (false, qp, base, 32, 0x77, 5 << 32 ^ 9),
                    (false, qp, base.add(32), 17, 0x77, 5 << 32 ^ 10),
                    (true, qp, base.add(32), 24, 0x77, 5 << 32 ^ 9),
                    (
                        false,
                        qp,
                        base.add(3 * 32 + FRAME),
                        FRAME as u32,
                        0x78,
                        protocol::TLShareDownlinkWorkID as u64
                    ),
                ]
            );
        });
        for result in [-1, libc::ENOMEM, 12345] {
            PROVIDER.with_borrow_mut(|p| p.result = result);
            assert_eq!(post_send(&context, 0, 5, 1, 32), result);
            assert_eq!(post_receives(&context, 5, 1, 0, 0, &[32; 3]), result);
        }
        PROVIDER.with_borrow_mut(|p| *p = Provider::default());
        let mut progress = ReceiveProgress::default();
        assert_eq!(
            poll_receive_progress(&context, 5, 9, &[32; 3], &mut progress, false, 3, false),
            0
        );
        for found in [-1, protocol::TLRangeDepth + 1] {
            PROVIDER.with_borrow_mut(|p| p.found = found);
            assert_eq!(
                poll_receive_progress(&context, 5, 9, &[32; 3], &mut progress, false, 3, false),
                libc::EIO
            );
        }
        PROVIDER.with_borrow(|p| {
            let receive = &raw mut device.receive;
            assert_eq!(p.polls, [(receive, protocol::TLRangeDepth); 3]);
        });
    }
}

/// A fenced lane posts nothing: every client post path, the stream check
/// included, is refused with ENOTCONN, also left in errno, before the
/// provider sees a request or a poll.
#[test]
fn a_fenced_lane_posts_nothing() {
    let banks = crate::cache::TLRemoteReaderCacheBankCount as usize;
    let mut f = Fixture::new(banks * protocol::TLRangeDepth as usize * 32 + 2 * FRAME);
    let context = f.context();
    let frame = [0x5a; FRAME];
    f.device.fence.set();
    // SAFETY: the fixture owns the slab, both CQs and the control.
    unsafe {
        assert_eq!(
            post_receives(&context, 7, 0, 0, 0, &[32; 3]),
            libc::ENOTCONN
        );
        assert_eq!(errno().0, libc::ENOTCONN);
        assert_eq!(post_send(&context, 0, 7, 0, 32), libc::ENOTCONN);
        assert_eq!(post_downlink(&context), libc::ENOTCONN);
        assert_eq!(send_uplink(&context, &frame), libc::ENOTCONN);
        assert_eq!(ready(&context), libc::ENOTCONN);
    }
    f.state(|m| assert!(m.posts.is_empty() && m.polls == 0));
    // Unfenced, the same lane posts again.
    f.reset(Mock::default());
    // SAFETY: as above.
    assert_eq!(unsafe { post_receives(&context, 7, 0, 0, 0, &[32; 3]) }, 0);
    f.state(|m| assert_eq!(m.posts.len(), 3));
}

/// An error completion or a failed poll fences the lane, whichever wait
/// meets it; a completion that is merely unexpected fails the wait as a
/// protocol error and leaves the fence to the session's failure.
#[test]
fn error_completions_and_failed_polls_fence_the_lane() {
    let mut f = Fixture::new(3 * 32 + 2 * FRAME);
    let context = f.context();
    let id = 0x1234_5678_u64;
    let frame = [0x5a; FRAME];
    let flushed = Record {
        status: ibv::IBV_WC_WR_FLUSH_ERR,
        ..Record::default()
    };
    // SAFETY: the fixture owns the slab, both CQs and the control.
    unsafe {
        for path in 0..3 {
            for (found, records, fenced) in [
                (1, [flushed; 3], true),
                (-1, [Record::default(); 3], true),
                (1, [record(ibv::IBV_WC_RECV, 31, id << 32); 3], false),
            ] {
                f.reset(Mock {
                    found,
                    records,
                    ..Mock::default()
                });
                let code = match path {
                    0 => poll_receives(&context, id, 0, &[32]),
                    1 => send_uplink(&context, &frame),
                    _ => poll_send(&context, 1),
                };
                assert_ne!(code, 0, "{path} {found}");
                assert_eq!(f.fenced(), fenced, "{path} {found}");
                if fenced {
                    // Nothing posts once fenced, whatever the path.
                    let posts = f.state(|m| m.posts.len());
                    assert_eq!(post_receives(&context, id, 0, 0, 0, &[32]), libc::ENOTCONN);
                    assert_eq!(f.state(|m| m.posts.len()), posts);
                }
            }
        }
    }
}

/// A lane fenced while it waits, as the control watch or the link watcher
/// fences it from another thread, ends the wait at its next liveness check,
/// 1024 polls on, long before the CQ deadline (the clock never moves).
#[test]
fn a_lane_fenced_during_a_wait_ends_it_at_the_next_check() {
    let mut f = Fixture::new(3 * 32 + 2 * FRAME);
    let context = f.context();
    let fence = Some(ptr::NonNull::from(&f.device.fence));
    for fence_at in [1, 700, 1024] {
        f.reset(Mock {
            fence_at,
            fence,
            ..Mock::default()
        });
        // SAFETY: the fixture owns the slab, both CQs and the control.
        let code = unsafe { poll_receives(&context, 9, 0, &[32; 3]) };
        assert_eq!(code, libc::EIO);
        f.state(|m| assert_eq!((m.polls, m.probes), (1024, 0)));
        assert!(f.fenced());
    }
}

/// Before a stream's first post its idle lane's fence is checked, and only
/// that: the check neither polls nor reads the queue pair's state, which on
/// libthunderboltrdma cannot show an idle lane dead (verbs::ready). An
/// unfenced lane passes even with an error completion scripted and a state
/// of ERR; a fenced one is refused.
#[test]
fn a_stream_checks_only_its_lanes_fence_before_its_first_post() {
    let mut f = Fixture::new(3 * 32 + 2 * FRAME);
    let context = f.context();
    let flushed = Record {
        status: ibv::IBV_WC_WR_FLUSH_ERR,
        ..Record::default()
    };
    // SAFETY: the fixture owns the slab, both CQs and the control.
    unsafe {
        f.reset(Mock {
            found: 1,
            records: [flushed; 3],
            ..Mock::default()
        });
        f.device.qp.state = ibv::IBV_QPS_ERR;
        assert_eq!(ready(&context), 0);
        assert!(!f.fenced());
        f.device.fence.set();
        assert_eq!(ready(&context), libc::ENOTCONN);
        f.state(|m| assert!(m.polls == 0 && m.posts.is_empty()));
    }
}

/// A lane the link watcher fences, once IOKit reports its device's peer
/// interface ended, posts nothing: its stream check and every post path are
/// refused before the provider sees a request or a poll. A lane on another
/// device posts as before.
#[test]
fn a_lane_whose_peer_interface_ends_posts_nothing() {
    crate::iokit_hooks::interface(b"rdma_test50", 350);
    crate::iokit_hooks::interface(b"rdma_test51", 351);
    let banks = crate::cache::TLRemoteReaderCacheBankCount as usize;
    let mut f = Fixture::new(banks * protocol::TLRangeDepth as usize * 32 + 2 * FRAME);
    let fence = std::sync::Arc::new(crate::fence::Fence::new());
    let other = std::sync::Arc::new(crate::fence::Fence::new());
    let _watched = crate::link_watch::watch(b"rdma_test50", &fence);
    let _other = crate::link_watch::watch(b"rdma_test51", &other);
    let mut context = f.context();
    context.fence = std::sync::Arc::as_ptr(&fence);
    let frame = [0x5a; FRAME];
    assert_eq!(crate::iokit_hooks::end(Some(350)), 0);
    assert!(fence.is_set() && !other.is_set());
    // SAFETY: the fixture owns the slab, both CQs and the control.
    unsafe {
        assert_eq!(ready(&context), libc::ENOTCONN);
        assert_eq!(
            post_receives(&context, 7, 0, 0, 0, &[32; 3]),
            libc::ENOTCONN
        );
        assert_eq!(post_send(&context, 0, 7, 0, 32), libc::ENOTCONN);
        assert_eq!(post_downlink(&context), libc::ENOTCONN);
        assert_eq!(send_uplink(&context, &frame), libc::ENOTCONN);
    }
    f.state(|m| assert!(m.posts.is_empty() && m.polls == 0));
    // The other device's lane posts.
    context.fence = std::sync::Arc::as_ptr(&other);
    // SAFETY: as above.
    assert_eq!(unsafe { post_receives(&context, 7, 0, 0, 0, &[32; 3]) }, 0);
    f.state(|m| assert_eq!(m.posts.len(), 3));
}

/// A receive wait's sleep bound starts at its group's first receive post,
/// and once a poll saw a frame land after an earlier poll, at that earlier
/// poll too, covering the frames up to the awaited one that have not landed.
#[test]
fn receive_waits_bound_their_sleep_by_the_frames_still_to_cross() {
    let lengths = [64 + (1 << 20); 3];
    let mut progress = ReceiveProgress::default();
    let start = Instant::now();
    // The first poll of a wait saw a frame land: no earlier poll bounds it.
    progress.seen[0] = true;
    progress.paced(start, true);
    assert_eq!(progress.crossed(&lengths, 3), None);
    let empty = start + std::time::Duration::from_micros(5);
    progress.paced(empty, false);
    assert_eq!(progress.crossed(&lengths, 3), None);
    // A later poll saw frame 1: frames 1 and 2 crossed after `empty`.
    progress.seen[1] = true;
    progress.paced(empty + std::time::Duration::from_micros(5), true);
    let one = u64::from(lengths[2]);
    assert_eq!(
        progress.crossed(&lengths, 3),
        Some(pace::crossed(empty, one))
    );
    assert_eq!(progress.crossed(&lengths, 2), None);
    // The lane's next group lands after frame 1 too: its first frame, after
    // `empty`, with nothing of its own seen or posted.
    let next = progress.following();
    assert_eq!((next.seen, next.completed), ([false; 3], 0));
    assert_eq!(
        next.crossed(&lengths, 1),
        Some(pace::crossed(empty, u64::from(lengths[0])))
    );
    // A frame seen out of order follows those before it: none is left, even
    // past the frames the wait waits for.
    let mut progress = ReceiveProgress::default();
    progress.paced(start, false);
    progress.seen[2] = true;
    progress.paced(empty, true);
    assert_eq!(progress.crossed(&lengths, 3), None);
    assert_eq!(progress.crossed(&lengths, 1), None);
    // Before any frame landed, the group's post bounds every frame: all of
    // them crossed after it.
    let mut progress = ReceiveProgress {
        posted: Some(start),
        ..ReceiveProgress::default()
    };
    let all = lengths.iter().map(|&length| u64::from(length)).sum();
    assert_eq!(
        progress.crossed(&lengths, 1),
        Some(pace::crossed(start, u64::from(lengths[0])))
    );
    assert_eq!(
        progress.crossed(&lengths, 3),
        Some(pace::crossed(start, all))
    );
    // Once a frame landed, the later of the two bounds holds.
    progress.paced(start, false);
    progress.seen[0] = true;
    progress.paced(empty, true);
    assert_eq!(
        progress.crossed(&lengths, 3),
        Some(pace::crossed(start, all).max(pace::crossed(start, 2 * one)))
    );
}

/// A lane's post log answers the latest post that holds a frame's receive,
/// and forgets the oldest once it is full.
#[test]
fn the_post_log_answers_the_latest_post_of_a_frame() {
    let posts = Posts::default();
    let start = Instant::now();
    let later = start + std::time::Duration::from_micros(7);
    posts.record(5, 0, 3, start);
    assert_eq!(posts.posted(5, 0), Some(start));
    assert_eq!(posts.posted(5, 2), Some(start));
    assert_eq!(posts.posted(5, 3), None);
    assert_eq!(posts.posted(6, 0), None);
    // A retry posts the frame again: the later post bounds it.
    posts.record(5, 2, 1, later);
    assert_eq!(posts.posted(5, 2), Some(later));
    assert_eq!(posts.posted(5, 1), Some(start));
    for index in 0..POSTS as u64 {
        posts.record(9, index, 1, later);
    }
    assert_eq!(posts.posted(5, 1), None);
    assert_eq!(posts.posted(9, 0), Some(later));
}
