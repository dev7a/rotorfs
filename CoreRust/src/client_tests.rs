//! TCP request/response and exact payload assertions through the internal client.
use super::*;
use crate::protocol;
use crate::{
    control::Control,
    control_hooks::{self, Peer},
};
use std::{cell::Cell, ptr};
const ID: u64 = 0x9182736455463728;
const HANDLE: u64 = 91;
const OFFSET: u64 = 177;
const P: usize = TLSharePayloadBytes as usize;
const R: usize = size_of::<protocol::TLShareResponseWire>();
fn pattern(i: usize) -> u8 {
    (i * 13 + i / 149) as u8
}
thread_local! {static ACTIVE:Cell<*mut Fixture>=const {Cell::new(ptr::null_mut())};}
struct Fixture {
    owner: Box<Control>,
    input: Vec<u8>,
    output: Vec<u8>,
    consumed: usize,
    reads: usize,
    writes: usize,
    fail_read: usize,
    fail_write: usize,
}
/// The made-up peer: an untimed transfer against the active fixture, a read
/// as recv and a write as send.
fn transfer(b: *mut u8, n: usize, writing: bool, socket: bool) -> Result<usize, c_int> {
    assert!(socket);
    ACTIVE.with(|p| {
        // SAFETY: the synchronous fixture installs its address during the
        // transaction only; calls do not reenter or keep references to the
        // fixture or byte range.
        let f = unsafe { &mut *p.get() };
        if writing {
            f.writes += 1;
            if f.writes == f.fail_write {
                return Err(libc::ECANCELED);
            }
        } else {
            f.reads += 1;
            if f.reads == f.fail_read || n > f.input.len() - f.consumed {
                return Err(libc::ECONNRESET);
            }
        }
        // SAFETY: n-byte transfer storage is exclusively borrowed for reads,
        // initialized and immutable for writes; fixture allocations are disjoint.
        unsafe {
            if writing {
                f.output.extend_from_slice(slice::from_raw_parts(b, n));
            } else {
                ptr::copy_nonoverlapping(f.input.as_ptr().add(f.consumed), b, n);
                f.consumed += n;
            }
        }
        Ok(n)
    })
}
fn poll(_: bool, _: c_int) -> Result<(c_int, c_int), c_int> {
    Ok((0, 0))
}
fn duplicate() -> Result<c_int, c_int> {
    Err(libc::EBADF)
}
const PEER: Peer = Peer {
    transfer,
    poll,
    duplicate,
};
impl Fixture {
    fn new() -> Self {
        let owner = crate::control::create(control_hooks::open(PEER)).unwrap();
        Self {
            owner,
            input: Vec::new(),
            output: Vec::new(),
            consumed: 0,
            reads: 0,
            writes: 0,
            fail_read: 0,
            fail_write: 0,
        }
    }
    fn response(&mut self, n: usize, status: c_int) {
        let mut r = Response([0; R]);
        for (at, n) in [
            (0, protocol::TLShareResponseMagic as u64),
            (4, protocol::TLShareProtocolVersion as u64),
            (8, status as u64),
            (12, protocol::TLShareItemTypeFile as u64),
        ] {
            r.0[at..at + 4].copy_from_slice(&(n as u32).to_be_bytes());
        }
        for (at, n) in [
            (16, ID),
            (24, HANDLE),
            (32, 5),
            (40, n as u64),
            (48, OFFSET + n as u64),
            (56, 4096),
        ] {
            r.0[at..at + 8].copy_from_slice(&n.to_be_bytes());
        }
        self.input.extend_from_slice(&r.0);
    }
    fn frames(&mut self, length: usize) {
        for (sequence, start) in (0..length).step_by(P).enumerate() {
            let payload: Vec<_> = (start..length.min(start + P)).map(pattern).collect();
            let mut h = [0; size_of::<protocol::TLShareDataHeader>()];
            let sum = crate::crc::checksum(&payload);
            DataHeader::new(
                ID,
                sequence as u64,
                OFFSET + start as u64,
                payload.len() as u32,
                sum,
            )
            .encode(&mut h);
            self.input.extend_from_slice(&h);
            self.input.extend_from_slice(&payload);
        }
    }
    fn run(&mut self, b: *mut u8, length: usize, writing: bool) -> ClientResult {
        let c = ClientContext {
            control: ptr::from_ref(self.owner.as_ref()),
        };
        ACTIVE.with(|p| {
            assert!(p.get().is_null());
            p.set(ptr::from_mut(self));
        });
        // SAFETY: caller supplies a retained source/destination or intentionally invalid
        // bounds rejected before use. Context and owner remain live through return.
        let r = unsafe {
            if writing {
                write_segments(
                    &c,
                    ID,
                    HANDLE,
                    OFFSET,
                    &[crate::client_write::Segment { bytes: b, length }],
                    length,
                )
            } else {
                read_tcp(&c, ID, HANDLE, OFFSET, b, length, length)
            }
        };
        ACTIVE.with(|p| p.set(ptr::null_mut()));
        r
    }
    fn request(&self, length: usize, operation: u64) {
        let mut expected = [0; size_of::<protocol::TLShareRequestWire>()];
        for (at, value) in [
            (0, protocol::TLShareRequestMagic as u64),
            (4, protocol::TLShareProtocolVersion as u64),
            (8, operation),
        ] {
            expected[at..at + 4].copy_from_slice(&(value as u32).to_be_bytes());
        }
        for (at, value) in [(16, ID), (24, HANDLE), (40, OFFSET), (48, length as u64)] {
            expected[at..at + 8].copy_from_slice(&value.to_be_bytes());
        }
        assert_eq!(&self.output[..expected.len()], &expected);
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        ACTIVE.with(|p| p.set(ptr::null_mut()));
    }
}
#[test]
fn complete_transfers_and_canaries() {
    for n in [0, 1, P, P + 1, 3 * P + 37] {
        let mut f = Fixture::new();
        f.response(n, 0);
        f.frames(n);
        let mut storage = vec![0; n + 2];
        storage[0] = 19;
        storage[n + 1] = 27;
        let bytes = storage[1..].as_mut_ptr();
        let r = f.run(bytes, n, false);
        assert_eq!(
            (r.error, r.terminal, r.has_partial, f.consumed),
            (0, false, false, f.input.len())
        );
        assert_eq!((storage[0], storage[n + 1]), (19, 27));
        for i in 0..n {
            assert_eq!(storage[i + 1], pattern(i));
        }
        assert_eq!(Response(r.response).u64(32), 5);
        f.request(n, TLShareOperationRead as u64);
        f.input.clear();
        f.output.clear();
        f.consumed = 0;
        f.response(n, 0);
        f.response(n, 0);
        let r = f.run(bytes, n, true);
        assert_eq!(
            (r.error, r.terminal, r.has_partial, f.consumed),
            (0, false, false, f.input.len())
        );
        f.request(n, TLShareOperationWrite as u64);
        f.input.clear();
        f.frames(n);
        assert_eq!(
            &f.output[size_of::<protocol::TLShareRequestWire>()..],
            &f.input
        );
    }
}

#[test]
fn speculative_reads_validate_actual_range_and_all_admitted_frames() {
    let requested = 2 * P;
    for fault in 0..10 {
        let actual = match fault {
            1 => P - 1,         // Does not satisfy the foreground demand.
            2 => requested + 1, // Exceeds the writable requested range.
            _ => P + 17,
        };
        let minimum = match fault {
            8 => requested,     // Exact demand reads still reject short replies.
            9 => requested + 1, // Invalid bounds cannot consume the channel.
            _ => P,
        };
        let mut f = Fixture::new();
        f.response(actual, 0);
        f.frames(actual);
        if fault == 3 || fault == 4 {
            let size = if fault == 3 {
                OFFSET + actual as u64 - 1
            } else {
                OFFSET - 1
            };
            f.input[48..56].copy_from_slice(&size.to_be_bytes());
        } else if fault == 5 {
            *f.input.last_mut().unwrap() ^= 1; // CRC failure in partial final frame.
        } else if fault == 6 {
            f.input.pop(); // Final frame payload is incomplete.
        } else if fault == 7 {
            f.input[R + size_of::<protocol::TLShareDataHeader>() + P + 16] ^= 1;
        }
        let mut storage = vec![0x5a; requested + 2];
        let c = ClientContext {
            control: ptr::from_ref(f.owner.as_ref()),
        };
        ACTIVE.with(|p| {
            assert!(p.get().is_null());
            p.set(ptr::from_mut(&mut f));
        });
        // SAFETY: the disjoint destination has requested writable bytes, and
        // the mock control and context remain live for all synchronous reads.
        let r = unsafe {
            read_tcp(
                &c,
                ID,
                HANDLE,
                OFFSET,
                storage[1..].as_mut_ptr(),
                requested,
                minimum,
            )
        };
        ACTIVE.with(|p| p.set(ptr::null_mut()));
        let expected = match fault {
            0 => 0,
            5 => libc::EBADMSG,
            9 => libc::EINVAL,
            _ => libc::EPROTO,
        };
        assert_eq!(
            (r.error, r.terminal),
            (expected, fault != 0 && fault != 9),
            "fault {fault}"
        );
        assert!(!r.has_partial);
        assert_eq!((storage[0], storage[requested + 1]), (0x5a, 0x5a));
        if fault == 0 {
            assert_eq!(Response(r.response).transferred(), actual as u64);
            assert_eq!(f.consumed, f.input.len());
            for i in 0..actual {
                assert_eq!(storage[i + 1], pattern(i));
            }
            assert!(storage[actual + 1..].iter().all(|byte| *byte == 0x5a));
        } else if !matches!(fault, 5..=7) {
            assert!(storage.iter().all(|byte| *byte == 0x5a));
            assert_eq!(f.reads, usize::from(fault != 9));
        }
        if fault == 9 {
            assert_eq!(f.writes, 0);
        } else {
            f.request(requested, TLShareOperationRead as u64);
        }
    }
}

#[test]
fn response_frame_and_io_failures_preserve_partial_semantics() {
    let mut bytes = [0; 37];
    for writing in [false, true] {
        for fault in 0..6 {
            let mut f = Fixture::new();
            f.response(bytes.len(), if fault == 5 { libc::EACCES } else { 0 });
            if fault < 5 {
                f.input[[0, 4, 16, 24, 40][fault]] ^= 1;
            }
            let r = f.run(bytes.as_mut_ptr(), bytes.len(), writing);
            assert_eq!(
                (r.error, r.terminal, r.has_partial),
                (
                    if fault == 5 {
                        libc::EACCES
                    } else {
                        libc::EPROTO
                    },
                    fault != 5,
                    false
                )
            );
            assert_eq!((f.reads, f.writes), (1, 1));
        }
    }
    for status in [0, libc::ENOSPC, libc::EBADMSG, libc::EPROTO] {
        for fault in 0..4 {
            let mut f = Fixture::new();
            f.response(bytes.len(), 0);
            f.response(
                if fault == 1 {
                    38
                } else if fault == 2 {
                    13
                } else {
                    37
                },
                status,
            );
            if fault == 3 {
                f.input[R + 24] ^= 1;
            }
            let r = f.run(bytes.as_mut_ptr(), bytes.len(), true);
            if fault == 1 || fault == 3 || (status == 0 && fault == 2) {
                assert!(r.terminal && !r.has_partial && r.error != 0);
            } else if status != 0 {
                assert_eq!(
                    (r.error, r.has_partial, r.terminal),
                    (
                        status,
                        true,
                        status == libc::EBADMSG || status == libc::EPROTO
                    )
                );
                assert_eq!(
                    Response(r.response).transferred(),
                    if fault == 2 { 13 } else { 37 }
                );
            } else {
                assert_eq!((r.error, r.terminal, r.has_partial), (0, false, false));
            }
        }
    }
    for (i, field) in [0, 4, 8, 16, 24, 32, 36].iter().enumerate() {
        let mut f = Fixture::new();
        f.response(37, 0);
        f.frames(37);
        f.input[R + field] ^= 1;
        let r = f.run(bytes.as_mut_ptr(), 37, false);
        assert_eq!(
            (r.error, r.terminal, r.has_partial),
            (
                if i == 6 { libc::EBADMSG } else { libc::EPROTO },
                true,
                false
            )
        );
        assert_eq!(f.reads, if i == 6 { 3 } else { 2 });
    }
    for writing in [false, true] {
        for call in 1..=if writing { 2 } else { 3 } {
            let mut f = Fixture::new();
            f.response(37, 0);
            if writing {
                f.response(37, 0);
            } else {
                f.frames(37);
            }
            f.fail_read = call;
            let r = f.run(bytes.as_mut_ptr(), 37, writing);
            assert_eq!(
                (r.error, r.terminal, r.has_partial),
                (
                    if (writing && call == 2) || (!writing && call == 3) {
                        libc::EPROTO
                    } else {
                        libc::ECONNRESET
                    },
                    true,
                    false
                )
            );
        }
    }
    for call in 1..=3 {
        let mut f = Fixture::new();
        f.response(37, 0);
        f.response(37, 0);
        f.fail_write = call;
        let r = f.run(bytes.as_mut_ptr(), 37, true);
        assert_eq!(
            (r.error, r.terminal, r.has_partial),
            (libc::ECANCELED, true, false)
        );
    }
}
#[test]
fn invalid_buffers_and_offsets_do_not_consume_control() {
    let mut f = Fixture::new();
    let mut byte = 0;
    for writing in [false, true] {
        let r = f.run(ptr::null_mut(), 1, writing);
        assert_eq!((r.error, r.terminal), (libc::EINVAL, false));
    }
    assert_eq!(
        f.run(&mut byte, TLShareMaximumReadBytes as usize + 1, false)
            .error,
        libc::EINVAL
    );
    let c = ClientContext {
        control: ptr::from_ref(f.owner.as_ref()),
    };
    // SAFETY: null context and overflowing offset are rejected before any storage access.
    unsafe {
        assert_eq!(
            read_tcp(ptr::null(), ID, HANDLE, 0, &mut byte, 1, 1).error,
            libc::EINVAL
        );
        assert_eq!(
            write_segments(
                &c,
                ID,
                HANDLE,
                u64::MAX,
                &[crate::client_write::Segment {
                    bytes: &byte,
                    length: 1
                }],
                1
            )
            .error,
            libc::EINVAL
        );
    }
    assert_eq!((f.reads, f.writes), (0, 0));
}

#[test]
fn destination_can_end_at_an_inaccessible_page() {
    // SAFETY: native query takes no memory and returns the host page size.
    let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
    assert!(page > 0);
    let page = page as usize;
    // SAFETY: new anonymous private mapping, no prior mapping overwritten.
    let guard = unsafe {
        libc::mmap(
            ptr::null_mut(),
            page * 2,
            libc::PROT_READ | libc::PROT_WRITE,
            libc::MAP_ANON | libc::MAP_PRIVATE,
            -1,
            0,
        )
    };
    assert_ne!(guard, libc::MAP_FAILED);
    // SAFETY: second page belongs exclusively to this test mapping.
    assert_eq!(
        // SAFETY: second page is exclusively owned by this test.
        unsafe { libc::mprotect(guard.cast::<u8>().add(page).cast(), page, libc::PROT_NONE,) },
        0
    );
    let mut f = Fixture::new();
    f.response(37, 0);
    f.frames(37);
    // SAFETY: exactly 37 writable bytes precede the protected page; a successful
    // bounded transfer must never read or write its inaccessible neighbor.
    let output = unsafe { guard.cast::<u8>().add(page - 37) };
    assert_eq!(f.run(output, 37, false).error, 0);
    // SAFETY: transfer finished and retained no pointer; consume the entire mapping once.
    assert_eq!(unsafe { libc::munmap(guard, page * 2) }, 0);
}
