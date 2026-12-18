//! Transfer assertions over a scripted stream, with the fixture file's reads
//! and writes shaped by a hook (file_hooks).
use super::*;
use crate::file_hooks::{self, Call};
use errno::{Errno, set_errno};
use std::{
    cell::Cell,
    fs::File,
    os::unix::{
        fs::{FileExt, MetadataExt},
        io::AsRawFd,
    },
    ptr,
};
const ID: u64 = 0x123456789abcdef0;
const OFFSET: u64 = 137;
const P: usize = TLSharePayloadBytes as usize;
const H: usize = size_of::<protocol::TLShareDataHeader>();
thread_local! { static ACTIVE: Cell<*mut Fixture> = const { Cell::new(ptr::null_mut()) }; }
struct Fixture {
    file: File,
    stream: Vec<u8>,
    position: usize,
    reads: usize,
    writes: usize,
    read_error: c_int,
    write_error: c_int,
    file_error: c_int,
    fail_read: usize,
    committed: usize,
    fail_after: usize,
    short_write: usize,
    interrupt_read: bool,
    interrupt_write: bool,
    short_read: bool,
    zero_write: bool,
    oversized_write: bool,
    _hook: file_hooks::Installed,
}
/// The fixture of this thread's transfer, if one runs.
fn active<R>(call: impl FnOnce(&mut Fixture) -> R) -> Option<R> {
    ACTIVE.with(|p| {
        let fixture = p.get();
        // SAFETY: installed only during a synchronous test transfer on this
        // thread; the hook and the stream do not reenter this accessor or
        // retain references.
        (!fixture.is_null()).then(|| call(unsafe { &mut *fixture }))
    })
}
fn pattern(i: usize) -> u8 {
    (i * 31 + i / 251) as u8
}
/// A file read or write of the transfer the fixture runs, as the fixture
/// shapes it.
fn file_call(call: &Call) -> Option<isize> {
    active(|f| match *call {
        Call::Read {
            fd,
            bytes,
            count,
            offset,
        } => {
            let code = if std::mem::take(&mut f.interrupt_read) {
                libc::EINTR
            } else {
                f.file_error
            };
            if code != 0 {
                set_errno(Errno(code));
                return -1;
            }
            let count = count - usize::from(f.short_read);
            // SAFETY: the transfer's writable payload range.
            unsafe { file_hooks::system_pread(fd, bytes, count, offset) }
        }
        Call::Write {
            fd,
            bytes,
            count,
            offset,
        } => {
            let code = if std::mem::take(&mut f.interrupt_write) {
                libc::EINTR
            } else if f.committed >= f.fail_after {
                f.file_error
            } else {
                0
            };
            if code != 0 {
                set_errno(Errno(code));
                return -1;
            }
            if f.zero_write {
                return 0;
            }
            if f.oversized_write {
                return count as isize + 1;
            }
            let count = if f.short_write == 0 {
                count
            } else {
                count.min(f.short_write)
            };
            // SAFETY: the transfer's initialized payload range.
            let n = unsafe { file_hooks::system_pwrite(fd, bytes, count, offset) };
            f.committed += n.max(0) as usize;
            n
        }
        Call::Gather { .. } => unreachable!("a TCP transfer writes with pwrite"),
    })
}
/// The transfer's channel: the fixture's scripted stream.
struct Stream;
impl super::Stream for Stream {
    fn read(&self, b: &mut [u8]) -> Result<(), c_int> {
        active(|f| {
            f.reads += 1;
            if f.read_error != 0 && f.reads == f.fail_read {
                return Err(f.read_error);
            }
            if b.len() > f.stream.len() - f.position {
                return Err(libc::ECONNRESET);
            }
            b.copy_from_slice(&f.stream[f.position..f.position + b.len()]);
            f.position += b.len();
            Ok(())
        })
        .unwrap()
    }
    fn write(&self, b: &[u8]) -> Result<(), c_int> {
        active(|f| {
            f.writes += 1;
            if f.write_error != 0 {
                return Err(f.write_error);
            }
            f.stream.extend_from_slice(b);
            Ok(())
        })
        .unwrap()
    }
}
impl Fixture {
    fn new() -> Self {
        use std::sync::atomic::{AtomicU64, Ordering};
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let path = std::env::temp_dir().join(format!(
            "rotorfs-tcp-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        // A run killed before the remove below leaves the name, and a later
        // process may have its ID: such a file goes first.
        let _ = std::fs::remove_file(&path);
        let file = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .open(&path)
            .unwrap();
        std::fs::remove_file(path).unwrap();
        // The hook claims only this file's calls, and only while its transfer
        // runs on this thread.
        let metadata = file.metadata().unwrap();
        let identity = (metadata.dev(), metadata.ino());
        let hook = file_hooks::install(move |call| {
            if file_hooks::identity(call.fd()) == Some(identity) {
                file_call(call)
            } else {
                None
            }
        });
        Self {
            file,
            stream: Vec::new(),
            position: 0,
            reads: 0,
            writes: 0,
            read_error: 0,
            write_error: 0,
            file_error: 0,
            fail_read: 0,
            committed: 0,
            fail_after: 0,
            short_write: 0,
            interrupt_read: false,
            interrupt_write: false,
            short_read: false,
            zero_write: false,
            oversized_write: false,
            _hook: hook,
        }
    }
    fn activate(&mut self) {
        ACTIVE.with(|p| {
            assert!(p.get().is_null());
            p.set(ptr::from_mut(self));
        });
    }
    fn send(&mut self, length: usize) -> c_int {
        let fd = self.file.as_raw_fd();
        self.activate();
        let result = send_read(&Stream, fd, ID, OFFSET, length as u64);
        ACTIVE.with(|p| p.set(ptr::null_mut()));
        result
    }
    fn receive(&mut self, length: usize) -> TcpWriteResult {
        let fd = self.file.as_raw_fd();
        self.activate();
        let result = receive_write(&Stream, fd, ID, OFFSET, length as u64);
        ACTIVE.with(|p| p.set(ptr::null_mut()));
        result
    }
    fn frames(&mut self, length: usize) {
        for (sequence, start) in (0..length).step_by(P).enumerate() {
            let payload: Vec<_> = (start..length.min(start + P)).map(pattern).collect();
            let mut h = [0; H];
            DataHeader::new(
                ID,
                sequence as u64,
                OFFSET + start as u64,
                payload.len() as u32,
            )
            .checked()
            .sealed(&payload)
            .encode(&mut h);
            self.stream.extend_from_slice(&h);
            self.stream.extend_from_slice(&payload);
        }
    }
    fn verify(&self, length: usize) {
        let mut actual = vec![0; length];
        assert_eq!(self.file.read_at(&mut actual, OFFSET).unwrap(), length);
        assert!(actual.iter().enumerate().all(|(i, b)| *b == pattern(i)));
        assert_eq!(
            self.file.metadata().unwrap().len(),
            if length == 0 {
                0
            } else {
                OFFSET + length as u64
            }
        );
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        ACTIVE.with(|p| p.set(ptr::null_mut()));
    }
}
#[test]
fn transfers_and_read_failures() {
    for size in [0, 1, P - 1, P, P + 1, 3 * P + 123] {
        let mut f = Fixture::new();
        let source: Vec<_> = (0..size).map(pattern).collect();
        f.file.write_all_at(&source, OFFSET).unwrap();
        f.interrupt_read = true;
        assert_eq!(f.send(size), 0);
        let actual = std::mem::take(&mut f.stream);
        f.frames(size);
        assert_eq!(actual, f.stream);
        f.file.set_len(0).unwrap();
        f.short_write = 7919;
        f.interrupt_write = true;
        let r = f.receive(size);
        assert_eq!(
            (
                r.completed,
                r.received,
                r.status,
                r.transport_error,
                r.stream_in_step
            ),
            (size as u64, size as u64, 0, 0, true)
        );
        f.verify(size);
    }
    for fault in 0..3 {
        let mut f = Fixture::new();
        f.file.write_all_at(&[0; 123], OFFSET).unwrap();
        if fault == 0 {
            f.file_error = libc::EACCES;
        } else if fault == 1 {
            f.short_read = true;
        } else {
            f.write_error = libc::EPIPE;
        }
        assert_eq!(
            f.send(123),
            if fault == 0 {
                libc::EACCES
            } else if fault == 1 {
                libc::EIO
            } else {
                libc::EPIPE
            }
        );
    }
}
#[test]
fn write_refusals_draining_framing_and_exact_prefixes() {
    let length = 2 * P + 37;
    for fault in 0..5 {
        let mut f = Fixture::new();
        f.frames(length);
        if fault < 2 {
            f.file_error = if fault == 0 {
                libc::ENOSPC
            } else {
                libc::EBADMSG
            };
            f.short_write = 123;
            f.fail_after = 123;
        }
        if fault == 2 {
            f.zero_write = true;
        }
        if fault == 3 {
            f.oversized_write = true;
        }
        if fault == 4 {
            f.stream[H] ^= 1;
        }
        let r = f.receive(length);
        let prefix = if fault < 2 { 123 } else { 0 };
        assert_eq!(
            (r.completed, r.received, r.transport_error, r.stream_in_step),
            (prefix as u64, length as u64, 0, true)
        );
        assert_eq!(
            r.status,
            if fault == 0 {
                libc::ENOSPC
            } else if fault == 1 || fault == 4 {
                libc::EBADMSG
            } else {
                libc::EIO
            }
        );
        assert_eq!(f.position, f.stream.len());
        f.verify(prefix);
    }
    for field in [0, 4, 8, 16, 24, 32] {
        let mut f = Fixture::new();
        f.frames(37);
        f.stream[field] ^= 1;
        let r = f.receive(37);
        assert_eq!(
            (
                r.status,
                r.transport_error,
                r.stream_in_step,
                r.completed,
                r.received
            ),
            (libc::EPROTO, 0, false, 0, 0)
        );
        assert_eq!((f.reads, f.position), (1, H));
        f.verify(0);
    }
    for bad in [None, Some(0), Some(P as u32 + 1), Some(38)] {
        let mut f = Fixture::new();
        f.frames(P + 37);
        f.file_error = libc::ENOSPC;
        if let Some(n) = bad {
            f.stream[H + P + 32..H + P + 36].copy_from_slice(&n.to_be_bytes());
        } else {
            f.stream[H + P] ^= 1;
        }
        let r = f.receive(P + 37);
        assert_eq!(
            (
                r.status,
                r.stream_in_step,
                r.transport_error,
                r.completed,
                r.received
            ),
            (libc::ENOSPC, false, 0, 0, P as u64)
        );
        assert_eq!(f.reads, 3);
    }
    for call in 1..=4 {
        let mut f = Fixture::new();
        f.frames(length);
        f.read_error = libc::ETIMEDOUT;
        f.fail_read = call;
        if call > 2 {
            f.file_error = libc::ENOSPC;
        }
        let r = f.receive(length);
        assert_eq!(
            (r.transport_error, r.completed, r.received),
            (libc::ETIMEDOUT, 0, if call > 2 { P as u64 } else { 0 })
        );
    }
    let mut f = Fixture::new();
    f.frames(37);
    f.stream.pop();
    let r = f.receive(37);
    assert_eq!(
        (r.transport_error, r.completed, r.received),
        (libc::ECONNRESET, 0, 0)
    );
    let mut f = Fixture::new();
    f.frames(length);
    f.read_error = libc::ECONNRESET;
    f.fail_read = 3;
    let r = f.receive(length);
    assert_eq!(
        (r.transport_error, r.completed, r.received),
        (libc::ECONNRESET, P as u64, P as u64)
    );
    f.verify(P);
}
#[test]
fn invalid_ranges() {
    // Rejected ranges never reach the stream or a descriptor.
    assert_eq!(send_read(&Stream, -1, ID, u64::MAX, 1), libc::EINVAL);
    assert_eq!(
        send_read(&Stream, -1, ID, 0, TLShareMaximumReadBytes as u64 + 1),
        libc::EINVAL
    );
    assert_eq!(
        receive_write(&Stream, -1, ID, 0, TLShareMaximumWriteBytes as u64 + 1).transport_error,
        libc::EINVAL
    );
    assert_eq!(
        receive_write(&Stream, -1, ID, u64::MAX, 1).transport_error,
        libc::EINVAL
    );
}
