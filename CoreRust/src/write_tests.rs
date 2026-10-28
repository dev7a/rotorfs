//! The write engine's ring, retries and commits over a made-up queue pair
//! (ibv::fake) whose receive CQ delivers every posted slot at each poll, and a
//! file whose pwrites a hook (file_hooks) can interrupt, shorten and fail.
use super::*;
use crate::protocol;
use crate::{
    crc::checksum as crc,
    file_hooks::{self, Call},
    ibv::fake::{self, Device},
};
use errno::{Errno, set_errno};
use std::{
    cell::Cell,
    fs::File,
    os::unix::{fs::FileExt, io::AsRawFd},
    ptr,
    sync::{
        OnceLock,
        atomic::{AtomicI32, Ordering},
    },
    time::Instant,
};
const P: usize = protocol::TLSharePayloadBytes as usize;
const HEADER: usize = size_of::<protocol::TLShareDataHeader>();
const S: usize = protocol::TLShareSlotBytes as usize;
const D: usize = protocol::TLShareDepth as usize;
const OK: u32 = ibv::IBV_WC_SUCCESS;
const RECV: u32 = ibv::IBV_WC_RECV;
const ID: u64 = 731;
const OFFSET: u64 = 17;
thread_local! { static ACTIVE:Cell<*mut Fixture>=const { Cell::new(ptr::null_mut()) }; }
struct Fixture {
    /// Removed before the file closes: the hook claims its descriptor.
    _hook: file_hooks::Installed,
    file: File,
    device: Box<Device>,
    stop: AtomicI32,
    slab: Vec<u8>,
    length: u64,
    /// The write's table: one range at OFFSET unless a test names others.
    extents: Vec<WriteExtent>,
    posted: [Option<u64>; D],
    delivered: [Option<u64>; D],
    posts: usize,
    polls: usize,
    completions: usize,
    writes: usize,
    /// Window acknowledgements sent: (next, status).
    acks: Vec<(u64, c_int)>,
    corrupt_attempts: u32,
    corrupt_seen: u32,
    corrupt_sequence: u64,
    completion_fault: u32,
    post_error: c_int,
    ack_error: c_int,
    write_error: c_int,
    stopped: bool,
    timeout: bool,
    /// Stop the lane once this many polls found nothing.
    stop_after: Option<usize>,
    /// What the lane's channel check answers, and how often it was asked.
    closed: c_int,
    checks: usize,
    timeout_seconds: f64,
    interrupt: bool,
    /// The interrupted pwrite comes with a stop, as a lane's stop may.
    interrupt_stops: bool,
    short_write: usize,
    fail_after: u64,
    committed: u64,
}
fn active<R>(call: impl FnOnce(&mut Fixture) -> R) -> R {
    ACTIVE.with(|p| {
        assert!(!p.get().is_null());
        // SAFETY: the synchronous fixture installs its address only during run; no callback reentry or escaping references.
        call(unsafe { &mut *p.get() })
    })
}
fn pattern(s: u64, i: usize) -> u8 {
    (31 + s + i as u64 * 17 + i as u64 / 251) as u8
}
/// Data payload `s`'s whole bytes, derived once for the test binary: fills
/// copy it and checks compare with it. Message `s + 1` carries it.
fn message(s: u64) -> &'static [u8] {
    static PAYLOADS: [OnceLock<Vec<u8>>; 32] = [const { OnceLock::new() }; 32];
    PAYLOADS[s as usize].get_or_init(|| (0..P).map(|i| pattern(s, i)).collect())
}
impl Fixture {
    fn new(length: u64) -> Self {
        use std::sync::atomic::AtomicU64;
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let path = std::env::temp_dir().join(format!(
            "rotorfs-write-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        let file = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .open(&path)
            .unwrap();
        std::fs::remove_file(path).unwrap();
        let fd = file.as_raw_fd();
        Self {
            _hook: file_hooks::install(move |call| match *call {
                Call::Write {
                    fd: target,
                    bytes,
                    count,
                    offset,
                } if target == fd => Some(write_one(fd, bytes, count, offset)),
                _ => None,
            }),
            file,
            device: Device::new(no_send, post, poll, 0x77),
            stop: AtomicI32::new(0),
            slab: vec![0xa5; S * D],
            length,
            extents: vec![WriteExtent {
                offset: OFFSET,
                length,
            }],
            posted: [None; D],
            delivered: [None; D],
            posts: 0,
            polls: 0,
            completions: 0,
            writes: 0,
            acks: Vec::new(),
            corrupt_attempts: 0,
            corrupt_seen: 0,
            corrupt_sequence: 0,
            completion_fault: 0,
            post_error: 0,
            ack_error: 0,
            write_error: 0,
            stopped: false,
            timeout: false,
            stop_after: None,
            closed: 0,
            checks: 0,
            timeout_seconds: 0.025,
            interrupt: false,
            interrupt_stops: false,
            short_write: 0,
            fail_after: 0,
            committed: 0,
        }
    }
    /// Message `sequence`'s length on the wire.
    fn message_bytes(&self, sequence: u64) -> u32 {
        (HEADER + protocol::write_payload(sequence, self.extents.len(), self.length)) as u32
    }
    /// The data offset of file offset `offset`, in the range that holds it.
    fn data_offset(&self, offset: u64) -> u64 {
        let mut start = 0;
        for extent in &self.extents {
            if (extent.offset..extent.offset + extent.length).contains(&offset) {
                return start + offset - extent.offset;
            }
            start += extent.length;
        }
        panic!("offset {offset} is in no range");
    }
    fn fill(&mut self, sequence: u64, slot: usize) {
        let n = protocol::write_payload(sequence, self.extents.len(), self.length);
        assert!(n > 0);
        let mut table = vec![0; n];
        if sequence == 0 {
            protocol::encode_write_extents(&self.extents, &mut table);
        }
        let b = &mut self.slab[slot * S..(slot + 1) * S];
        b.fill(0);
        let payload = &mut b[HEADER..HEADER + n];
        if sequence == 0 {
            payload.copy_from_slice(&table);
        } else {
            payload.copy_from_slice(&message(sequence - 1)[..n]);
        }
        let mut sum = crc(payload);
        if sequence == self.corrupt_sequence {
            if self.corrupt_seen < self.corrupt_attempts {
                sum ^= 1;
            }
            self.corrupt_seen += 1;
        }
        let offset = protocol::write_data_offset(sequence);
        DataHeader::new(ID, sequence, offset, n as u32, sum).encode(b);
    }
    fn context(&mut self) -> WriteContext {
        ACTIVE.with(|p| {
            assert!(p.get().is_null());
            p.set(ptr::from_mut(self));
        });
        self.stop.store(i32::from(self.stopped), Ordering::SeqCst);
        let (slab, length) = (self.slab.as_mut_ptr(), self.slab.len());
        WriteContext {
            queue: self.device.queue(slab, length, length, S as u32),
            stop: Stop {
                own: &self.stop,
                process: ptr::null(),
            },
            channel: ptr::null_mut(),
            closed: channel,
            slab,
            slab_bytes: length,
            message_bytes: S as u32,
            depth: D as u32,
            timeout_seconds: self.timeout_seconds,
        }
    }
    fn run(&mut self) -> WriteResult {
        let fd = self.file.as_raw_fd();
        let (count, length) = (self.extents.len(), self.length);
        let c = self.context();
        // SAFETY: fixture owns idle slots, descriptor and callbacks through synchronous return.
        let r = unsafe { receive(&c, fd, ID, count, length, &mut Acks) };
        ACTIVE.with(|p| p.set(ptr::null_mut()));
        r
    }
    fn absorb(&mut self) -> Result<(), c_int> {
        let (count, length) = (self.extents.len(), self.length);
        let c = self.context();
        // SAFETY: as in run; no descriptor is used.
        let r = unsafe { absorb(&c, ID, count, length) };
        ACTIVE.with(|p| p.set(ptr::null_mut()));
        r
    }
    /// The file holds the first `written` data bytes in their ranges, and
    /// ends where they reach.
    fn verify(&self, written: u64) {
        assert_eq!(
            self.file.metadata().unwrap().len(),
            protocol::write_extents_reach(&self.extents, written)
        );
        let mut start = 0;
        for extent in protocol::write_extents_part(&self.extents, 0, written) {
            let mut b = vec![0; extent.length as usize];
            assert_eq!(self.file.read_at(&mut b, extent.offset).unwrap(), b.len());
            for (i, byte) in b.iter().enumerate() {
                let data = start + i;
                assert_eq!(*byte, message((data / P) as u64)[data % P]);
            }
            start += b.len();
        }
    }
    fn write(&mut self, b: &[u8], offset: u64, error: &mut c_int) -> isize {
        self.writes += 1;
        if std::mem::take(&mut self.interrupt) {
            if self.interrupt_stops {
                self.stop.store(1, Ordering::SeqCst);
            }
            *error = libc::EINTR;
            return -1;
        }
        if self.write_error != 0 && self.committed >= self.fail_after {
            *error = self.write_error;
            return -1;
        }
        let n = if self.short_write == 0 {
            b.len()
        } else {
            b.len().min(self.short_write)
        };
        // SAFETY: the engine's payload bytes, written past this binary's
        // hook to the fixture's own file.
        let n = unsafe { file_hooks::system_pwrite(self.file.as_raw_fd(), b.as_ptr(), n, offset) };
        assert!(n >= 0);
        self.committed += n as u64;
        n
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        ACTIVE.with(|p| p.set(ptr::null_mut()));
    }
}
/// The engine's pwrite of the fixture's file.
fn write_one(fd: c_int, b: *const u8, n: usize, offset: u64) -> isize {
    active(|f| {
        assert_eq!(fd, f.file.as_raw_fd());
        let sequence = f.data_offset(offset) / P as u64 + 1;
        let slot = sequence as usize % D;
        assert_eq!(f.delivered[slot], Some(sequence));
        assert_eq!(f.posted[slot], None);
        let mut error = 0;
        // SAFETY: the engine lends `n` initialized bytes for the call.
        let written = f.write(unsafe { slice::from_raw_parts(b, n) }, offset, &mut error);
        if written < 0 {
            set_errno(Errno(error));
        }
        written
    })
}
unsafe extern "C" fn no_send(
    _: *mut ibv::ibv_qp,
    _: *mut ibv::ibv_send_wr,
    _: *mut *mut ibv::ibv_send_wr,
) -> c_int {
    unreachable!("a write posts no SEND")
}
/// A write ring receive: its message's length in slot `sequence % depth`,
/// work ID `sequence`.
unsafe extern "C" fn post(
    qp: *mut ibv::ibv_qp,
    wr: *mut ibv::ibv_recv_wr,
    _: *mut *mut ibv::ibv_recv_wr,
) -> c_int {
    // SAFETY: the fixture's queue pair and the request posted on it.
    let (device, (bytes, length, key, sequence)) =
        unsafe { (Device::of((*qp).qp_context), fake::receive_of(wr)) };
    active(|f| {
        if f.post_error != 0 {
            return f.post_error;
        }
        let slot = sequence as usize % D;
        assert_eq!(
            (bytes, length, key),
            (
                f.slab[slot * S..].as_mut_ptr(),
                f.message_bytes(sequence),
                device.mr.lkey
            )
        );
        assert_eq!(f.posted[slot], None);
        f.posted[slot] = Some(sequence);
        f.delivered[slot] = None;
        f.posts += 1;
        0
    })
}
/// Delivers every posted slot, last slot first, unless the fixture times
/// out (nothing arrives) or fails the poll or a completion.
unsafe extern "C" fn poll(_: *mut ibv::ibv_cq, capacity: c_int, out: *mut ibv::ibv_wc) -> c_int {
    active(|f| {
        f.polls += 1;
        assert_eq!(capacity, RotorFSWriteCompletionBatch);
        if f.timeout {
            if f.stop_after == Some(f.polls) {
                f.stop.store(1, Ordering::SeqCst);
            }
            return 0;
        }
        if f.completion_fault == 6 {
            return -1;
        }
        let mut n = 0;
        for slot in (0..D).rev() {
            if let Some(sequence) = f.posted[slot].take() {
                f.fill(sequence, slot);
                let exact = f.message_bytes(sequence);
                // A failed or misdirected completion is otherwise a valid
                // receive of its slot, so its status or opcode alone refuses it.
                let (status, opcode, length, id) = match (n, f.completion_fault) {
                    (0, 1) => (ibv::IBV_WC_WR_FLUSH_ERR, RECV, exact, sequence),
                    (0, 2) => (OK, RECV, exact - 1, sequence),
                    (0, 3) => (OK, RECV, exact, u64::MAX),
                    (0, 7) => (OK, ibv::IBV_WC_SEND, exact, sequence),
                    _ => (OK, RECV, exact, sequence),
                };
                // SAFETY: the engine lends `capacity` records.
                unsafe { fake::complete(out, n, status, opcode, id, length) };
                n += 1;
                f.delivered[slot] = Some(sequence);
            }
        }
        assert!(n > 0);
        f.completions += n;
        match f.completion_fault {
            4 => {
                // SAFETY: as above; a second completion of the first slot.
                unsafe { ptr::copy_nonoverlapping(out, out.add(n), 1) };
                n += 1;
            }
            5 => return capacity + 1,
            _ => (),
        }
        n as c_int
    })
}
/// The lane's channel check: the fixture's answer.
unsafe extern "C" fn channel(_: *mut c_void) -> c_int {
    active(|f| {
        f.checks += 1;
        f.closed
    })
}
/// The downlink: records each acknowledgement, which must follow the posts
/// of the window it asks the client to send.
struct Acks;
impl Downlink for Acks {
    fn window_ack(&mut self, id: u64, next: u64, status: c_int) -> Result<(), c_int> {
        active(|f| {
            assert_eq!(id, ID);
            f.acks.push((next, status));
            let messages = protocol::write_messages(f.length);
            assert!(next < messages, "the last window is never acknowledged");
            let first = if status == 0 {
                next..messages.min(next + D as u64)
            } else {
                next..next + 1
            };
            for sequence in first {
                assert_eq!(f.posted[sequence as usize % D], Some(sequence));
            }
            match f.ack_error {
                0 => Ok(()),
                error => Err(error),
            }
        })
    }
}
#[test]
fn rings_retries_refusals_and_faults() {
    let window = TLShareWindowMessages as u64;
    for count in [1, 2, 3, 4, 10, 11, 12, 13, 24, 25, 30] {
        let length = count * P as u64 - 113;
        let mut f = Fixture::new(length);
        f.interrupt = true;
        f.short_write = 65537;
        let r = f.run();
        assert_eq!(
            (r.transport_error, r.status, r.written, r.retries),
            (0, 0, length, 0)
        );
        // The table, then the data.
        let messages = count + 1;
        assert_eq!(f.posts, messages as usize);
        // One acknowledgement per window but the last.
        let expected: Vec<_> = (1..messages.div_ceil(window))
            .map(|w| (w * window, 0))
            .collect();
        assert_eq!(f.acks, expected, "{count} data messages");
        f.verify(length);
    }
    // A damaged table, or data message: the server asks for it again.
    for (sequence, exhausted) in [(0, false), (2, false), (2, true)] {
        let mut f = Fixture::new(14 * P as u64 + 17);
        f.corrupt_sequence = sequence;
        f.corrupt_attempts = if exhausted { 100 } else { 1 };
        let r = f.run();
        assert_eq!(
            (r.transport_error, r.status, r.written, r.retries),
            (
                0,
                if exhausted { libc::EBADMSG } else { 0 },
                if exhausted { P as u64 } else { f.length },
                if exhausted {
                    TLShareMaximumRetries as u64
                } else {
                    1
                }
            )
        );
        // A spent retry budget sends no acknowledgement: the final frame
        // carries EBADMSG.
        let retry = (sequence, libc::EBADMSG);
        let expected = if exhausted {
            vec![retry; TLShareMaximumRetries as usize]
        } else {
            vec![retry, (window, 0)]
        };
        assert_eq!(f.acks, expected);
        f.verify(r.written);
    }
    for code in [libc::ENOSPC, libc::EBADMSG] {
        let mut f = Fixture::new(13 * P as u64);
        f.short_write = 13;
        f.fail_after = 13;
        f.write_error = code;
        let r = f.run();
        assert_eq!(
            (r.transport_error, r.status, r.written, r.retries),
            (0, code, 13, 0)
        );
        // The whole window drains, and no acknowledgement precedes the final.
        assert_eq!((f.posts, f.writes), (window as usize, 2));
        assert!(f.acks.is_empty());
        assert!(f.posted.iter().all(Option::is_none));
        f.verify(13);
    }
    for fault in 1..=7 {
        let mut f = Fixture::new(4 * P as u64);
        f.completion_fault = fault;
        let r = f.run();
        assert_eq!((r.transport_error, r.written, f.writes), (libc::EIO, 0, 0));
    }
    for fault in 0..4 {
        let mut f = Fixture::new(if fault == 3 { 13 * P as u64 } else { 1 });
        match fault {
            0 => f.timeout = true,
            1 => f.stopped = true,
            2 => f.post_error = libc::EIO,
            _ => f.ack_error = libc::EPIPE,
        }
        let r = f.run();
        assert_eq!(
            r.transport_error,
            match fault {
                0 => libc::ETIMEDOUT,
                1 => libc::EINTR,
                2 => libc::EIO,
                _ => libc::EPIPE,
            }
        );
        // A failed acknowledgement follows its whole committed window: the
        // table and 11 data messages.
        assert_eq!(
            r.written,
            if fault == 3 {
                (window - 1) * P as u64
            } else {
                0
            }
        );
    }
}
/// An interrupted pwrite is retried until the lane stops: a stop that
/// interrupts one fails its message with EINTR and writes nothing more, and
/// the window drains only as far as the stop lets it.
#[test]
fn a_stop_interrupting_a_pwrite_ends_the_commit() {
    for count in [1, 13] {
        let mut f = Fixture::new(count * P as u64);
        f.interrupt = true;
        f.interrupt_stops = true;
        let r = f.run();
        assert_eq!(
            (r.transport_error, r.status, r.written, f.writes),
            (if count == 1 { 0 } else { libc::EINTR }, libc::EINTR, 0, 1),
            "{count} messages"
        );
        assert!(f.acks.is_empty());
        f.verify(0);
    }
}
#[test]
fn refusal_absorbs_exactly_the_first_window() {
    for count in [1, 2, 12, 13, 30, 64] {
        let mut f = Fixture::new(count * P as u64 - 5);
        assert_eq!(f.absorb(), Ok(()));
        let window = (count + 1).min(TLShareWindowMessages as u64) as usize;
        assert_eq!((f.posts, f.completions, f.writes), (window, window, 0));
        assert!(f.acks.is_empty() && f.posted.iter().all(Option::is_none));
        f.verify(0);
    }
    let mut f = Fixture::new(4 * P as u64);
    f.timeout = true;
    assert_eq!(f.absorb(), Err(libc::ETIMEDOUT));
    let mut f = Fixture::new(4 * P as u64);
    f.completion_fault = 2;
    assert_eq!(f.absorb(), Err(libc::EIO));
}
#[test]
fn commit_identity_checksum_prefix_and_bounds() {
    for corrupt in [8, 16, 24, 32, 36] {
        let mut f = Fixture::new(4 * P as u64 + 77);
        f.fill(1, 1);
        f.slab[S + corrupt] ^= 1;
        let fd = f.file.as_raw_fd();
        let length = f.length;
        let c = f.context();
        // SAFETY: selected slot is idle and retained for the complete commit.
        let t = unsafe { Transfer::new(&c, fd, ID, 1, length) }.unwrap();
        assert_eq!(t.commit_message(1), (0, libc::EBADMSG));
        assert_eq!(t.commit_message(6), (0, libc::EINVAL));
        drop(t);
        ACTIVE.with(|p| p.set(ptr::null_mut()));
        f.verify(0);
    }
}
/// Data before its table, and a table whose ranges cannot be the write's,
/// are the client's protocol errors: nothing is written.
#[test]
fn a_write_needs_a_valid_table_first() {
    let range = |offset, length| WriteExtent { offset, length };
    let tables = [
        // Lengths that miss the frame's by a byte, each way.
        vec![range(OFFSET, 2 * P as u64)],
        vec![range(OFFSET, 2 * P as u64 + 2)],
        // An empty range, and one past the signed file offsets.
        vec![range(OFFSET, 0), range(OFFSET, 2 * P as u64 + 1)],
        vec![range(i64::MAX as u64, 2 * P as u64 + 1)],
    ];
    for table in tables {
        let mut f = Fixture::new(2 * P as u64 + 1);
        f.extents = table;
        let fd = f.file.as_raw_fd();
        let (count, length) = (f.extents.len(), f.length);
        for sequence in [1, 0] {
            f.fill(sequence, sequence as usize);
            let c = f.context();
            // SAFETY: as above.
            let t = unsafe { Transfer::new(&c, fd, ID, count, length) }.unwrap();
            assert_eq!(t.commit_message(sequence), (0, libc::EPROTO));
            drop(t);
            ACTIVE.with(|p| p.set(ptr::null_mut()));
        }
        assert_eq!(f.writes, 0);
    }
}
/// The data fills the table's ranges in order: out of file order, across
/// payload boundaries, each piece one pwrite at its own file offset. Ranges
/// that overlap make an invalid table.
#[test]
fn data_fills_scattered_ranges_in_table_order() {
    let range = |offset, length| WriteExtent { offset, length };
    let extents = vec![
        range(9 * P as u64, 4096),
        range(100, P as u64 - 4117),
        range(3 * P as u64 + 5, P as u64 + 20),
        range(7 * P as u64, 1),
    ];
    let length = extents.iter().map(|e| e.length).sum();
    let mut f = Fixture::new(length);
    f.extents = extents;
    let r = f.run();
    assert_eq!((r.transport_error, r.status, r.written), (0, 0, length));
    // The table and two data messages: the first holds the first two ranges
    // and 21 bytes of the third, the second the rest of the third and the
    // fourth.
    assert_eq!((f.posts, f.writes), (3, 5));
    f.verify(length);
    let mut f = Fixture::new(8192);
    f.extents = vec![range(OFFSET + 2048, 4096), range(OFFSET, 4096)];
    let r = f.run();
    assert_eq!((r.status, r.written, f.writes), (libc::EPROTO, 0, 0));
}
#[test]
fn invalid_contexts_never_post() {
    for fault in 0..8 {
        let mut f = Fixture::new(1);
        let mut c = f.context();
        let mut count = 1;
        let mut length = 1;
        match fault {
            0 => c.depth = 0,
            1 => c.message_bytes = 0,
            2 => c.slab_bytes = 1,
            3 => c.slab = ptr::null_mut(),
            4 => count = 0,
            5 => length = TLShareMaximumWriteBytes + 1,
            6 => count = TLShareMaximumWriteExtents as usize + 1,
            _ => (),
        }
        // SAFETY: bad context/range is rejected before any callback or descriptor access.
        let t = unsafe {
            Transfer::new(
                if fault == 7 { ptr::null() } else { &c },
                -1,
                ID,
                count,
                length as u64,
            )
        };
        assert_eq!(t.err(), Some(libc::EINVAL));
        assert_eq!(f.posts, 0);
    }
}

/// A write's receive wait ends at its deadline, on a stop checked before each
/// poll, and with the lane's TLS channel, checked once per 1024 polls that
/// find nothing: a write is answered on the downlink, so no TLS read would
/// notice the client leaving.
#[test]
fn receive_waits_end_with_the_deadline_stop_and_channel() {
    let mut f = Fixture::new(P as u64);
    f.timeout = true;
    let started = Instant::now();
    assert_eq!(f.run().transport_error, libc::ETIMEDOUT);
    assert!(f.checks > 0 && f.polls >= queue::CHECK_POLLS as usize * f.checks);
    // A closed channel ends the wait long before its deadline.
    let mut f = Fixture::new(P as u64);
    f.timeout = true;
    f.timeout_seconds = 60.;
    f.closed = libc::ECONNRESET;
    assert_eq!(f.run().transport_error, libc::ECONNRESET);
    assert_eq!((f.checks, f.polls), (1, queue::CHECK_POLLS as usize));
    assert!(started.elapsed() < std::time::Duration::from_secs(5));
    // A stop during the wait ends it before the next poll.
    let mut f = Fixture::new(P as u64);
    f.timeout = true;
    f.timeout_seconds = 60.;
    f.stop_after = Some(10);
    assert_eq!(f.run().transport_error, libc::EINTR);
    assert_eq!((f.checks, f.polls), (0, 10));
}
