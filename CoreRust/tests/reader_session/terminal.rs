//! The terminal classes: what fails a session for good and reports it once,
//! what loses the transport and reports nothing, and what the server refuses
//! without ending the session.
use crate::{
    big_endian::{put_u32, put_u64, u32_at, u64_at},
    broker::{Spy, install},
    core::{Options, Reader},
    hooks::POLL_MILLISECONDS,
    peer::{
        File, assert_peer_closed, expect_request, page, rdma_session, rdma_session_with,
        remove_scratch, response, scratch, tcp_session,
    },
    tcp::{Refill, TcpFiles},
    verbs::Damage,
};
use rotorfs_core::protocol;
use rotorfs_core::protocol::{Downlink, Request};
use std::{
    io::{Read, Write},
    net::Shutdown,
    os::unix::net::UnixStream,
    sync::{
        Arc,
        atomic::{AtomicU32, Ordering},
    },
    thread,
};

/// A terminally failed session: it failed and reported its end once, asked
/// the broker for nothing and answered for no resume, and its channel is
/// closed. An operation after the failure finds the session gone (EIO) and
/// asks nothing more, and invalidation adds nothing. The only path that asks
/// the broker again is the resume poll, which these cases hold off for a
/// minute.
fn assert_terminal(reader: &Reader, peer: &UnixStream, spy: &Spy) {
    assert!(reader.failed());
    assert_eq!(
        (spy.terminal(), spy.credentials(), spy.outcomes()),
        (1, 0, 0)
    );
    assert_peer_closed(peer);
    let after = reader.stat(b"/after-terminal-failure").failure;
    assert_eq!(code(after), Some(libc::EIO));
    assert_eq!((spy.terminal(), spy.credentials()), (1, 0));
    reader.invalidate();
    assert_eq!((spy.terminal(), spy.credentials()), (1, 0));
}
/// A TCP session whose server plays `serve` once the case's spy is in place,
/// failed by `trigger`, then checked as terminally failed.
pub(crate) fn terminal_failure(
    serve: impl FnOnce(&mut UnixStream) + Send + 'static,
    trigger: impl FnOnce(&Reader),
) {
    POLL_MILLISECONDS.store(60_000, Ordering::SeqCst);
    let options = Options::tcp(true);
    let (reader, mut peer) = tcp_session(options);
    let spy = install(Spy::new(options.connection));
    let observed = peer.try_clone().unwrap();
    let server = thread::spawn(move || serve(&mut peer));
    trigger(&reader);
    assert_terminal(&reader, &observed, &spy);
    server.join().unwrap();
    POLL_MILLISECONDS.store(20, Ordering::SeqCst);
}
fn code(failure: Option<(i32, String)>) -> Option<i32> {
    failure.map(|(code, _)| code)
}

/// A listing with a bad entry header, an unsafe entry name, or no identity
/// of its own directory fails the session. The entry name rules are pinned
/// in CoreRust/tests/protocol.rs.
pub(crate) fn invalid_directory_entries_fail_terminally() {
    for fault in 0..3 {
        terminal_failure(
            move |peer| {
                let request = expect_request(peer, protocol::TLShareOperationList as u64);
                let mut answer = response(&request);
                put_u32(&mut answer, 12, protocol::TLShareItemTypeDirectory as u32);
                put_u64(&mut answer, 64, if fault == 2 { 0 } else { 123 });
                if fault == 2 {
                    peer.write_all(&answer).unwrap();
                    return;
                }
                let mut entry = [0u8; size_of::<protocol::TLShareDirectoryEntryWire>()];
                put_u32(
                    &mut entry,
                    0,
                    if fault == 0 {
                        0
                    } else {
                        protocol::TLShareDirectoryMagic as u32
                    },
                );
                put_u32(&mut entry, 4, protocol::TLShareItemTypeFile as u32);
                put_u32(&mut entry, 12, 1);
                put_u32(&mut answer, 108, (entry.len() as u64 + 1) as u32);
                peer.write_all(&answer).unwrap();
                peer.write_all(&entry).unwrap();
                peer.write_all(if fault == 1 { b"/" } else { b"x" })
                    .unwrap();
            },
            |reader| {
                let listed = reader.list(b"/directory", 0);
                assert_eq!(code(listed.failure), Some(libc::EPROTO));
            },
        );
    }
}

/// A link's contents are 1 to TLShareMaximumSymlinkBytes bytes of UTF-8
/// with no NUL: an empty, a NUL, a longer or a non-UTF-8 payload fails the
/// session, the last with EILSEQ.
pub(crate) fn invalid_symlink_payloads_fail_terminally() {
    for fault in 0..4 {
        terminal_failure(
            move |peer| {
                let request = expect_request(peer, protocol::TLShareOperationReadSymlink as u64);
                let mut answer = response(&request);
                let length = match fault {
                    0 => 0,
                    1 | 2 => 1,
                    _ => protocol::TLShareMaximumSymlinkBytes as usize + 1,
                };
                put_u32(&mut answer, 108, length as u32);
                peer.write_all(&answer).unwrap();
                let fill = if fault == 2 { 0xff } else { 0 };
                peer.write_all(&vec![fill; length]).unwrap();
            },
            |reader| {
                let link = reader.metadata(
                    rotorfs_core::protocol::Request {
                        operation: protocol::TLShareOperationReadSymlink,
                        ..Default::default()
                    },
                    b"/link",
                    b"",
                );
                let expected = if fault == 2 {
                    libc::EILSEQ
                } else {
                    libc::EPROTO
                };
                assert_eq!(code(link.failure), Some(expected), "fault {fault}");
            },
        );
    }
}

/// An open, or a file's creation, answered with handle 0 fails the session.
pub(crate) fn invalid_handle_fails_terminally() {
    terminal_failure(
        |peer| {
            let request = expect_request(peer, protocol::TLShareOperationOpen as u64);
            peer.write_all(&response(&request)).unwrap();
        },
        |reader| {
            let opened = reader.open(b"/file", true);
            assert_eq!(code(opened.failure), Some(libc::EPROTO));
        },
    );
    terminal_failure(
        |peer| {
            let request = expect_request(peer, protocol::TLShareOperationCreateFile as u64);
            let mut answer = response(&request);
            put_u32(&mut answer, 12, protocol::TLShareItemTypeFile as u32);
            peer.write_all(&answer).unwrap();
        },
        |reader| {
            let created = reader.metadata(
                Request {
                    operation: protocol::TLShareOperationCreateFile,
                    ..Request::default()
                },
                b"file",
                b"",
            );
            assert_eq!(code(created.failure), Some(libc::EPROTO));
        },
    );
}

/// A TCP write the server answers for another handle leaves the write's
/// commit unknown: the session ends (EPROTO), and nothing is reported
/// written.
pub(crate) fn ambiguous_write_fails_terminally() {
    terminal_failure(
        |peer| {
            let request = expect_request(peer, protocol::TLShareOperationOpen as u64);
            let mut answer = response(&request);
            put_u64(&mut answer, 24, 17);
            peer.write_all(&answer).unwrap();
            let request = expect_request(peer, protocol::TLShareOperationWrite as u64);
            let mut answer = response(&request);
            put_u64(&mut answer, 24, 18);
            answer[40..48].copy_from_slice(&request[48..56]);
            peer.write_all(&answer).unwrap();
        },
        |reader| {
            let opened = reader.open(b"/file", true);
            assert!(opened.failure.is_none() && opened.handle == 17);
            let written = reader.write(17, 0, &[b"x"], 0);
            assert!(!written.success);
            assert_eq!(
                written.error,
                Some((libc::EPROTO, Some(AMBIGUOUS.to_owned())))
            );
            assert_eq!(written.written.unwrap_or(0), 0);
        },
    );
}
/// What a write whose commit is unknown is failed with.
const AMBIGUOUS: &str = "share write commit state is ambiguous; the session is closed";

/// An RDMA write whose data SEND fails ends the session, and the code the
/// caller is handed is the failure's own. The second pass ends the server's
/// side of the control channel before the SEND fails: a teardown that read
/// errno after closing would hand the filesystem that loss's ENOTCONN in
/// place of the write's EIO. The write holds the reader's monitor through
/// it all, so the control watch the end wakes cannot get in front of it.
pub(crate) fn rdma_ambiguous_write_fails_terminally() {
    POLL_MILLISECONDS.store(60_000, Ordering::SeqCst);
    for close_first in [false, true] {
        let options = Options::rdma(true);
        let files = vec![File {
            path: b"/file",
            handle: 29,
            size: 0,
        }];
        let (reader, control) = rdma_session(options, files);
        let endpoint = reader.endpoint();
        let opened = reader.open(b"/file", true);
        assert!(opened.failure.is_none() && opened.handle == 29);
        let spy = install(Spy::new(options.connection));
        let hold = endpoint.hold_send();
        let reader = Arc::new(reader);
        let writing = {
            let reader = Arc::clone(&reader);
            thread::spawn(move || reader.write(29, 0, &[b"x"], 0))
        };
        // The WRITE travels on the lane's uplink, where the server sees it.
        assert!(endpoint.written.wait(2.0), "the server took the WRITE");
        assert!(hold.entered.wait(2.0), "the write posted its data");
        if close_first {
            control.shutdown();
            control.assert_closed();
        }
        hold.release.signal();
        let written = writing.join().unwrap();
        assert!(!written.success);
        assert_eq!(written.error.map(|(code, _)| code), Some(libc::EIO));
        assert_eq!(written.written.unwrap_or(0), 0);
        assert!(reader.failed());
        assert_eq!((spy.terminal(), spy.credentials()), (1, 0));
        if !close_first {
            control.assert_closed();
        }
        reader.invalidate();
        assert_eq!(
            (spy.terminal(), spy.credentials(), spy.outcomes()),
            (1, 0, 0)
        );
    }
    POLL_MILLISECONDS.store(20, Ordering::SeqCst);
}

/// A response that is not one fails the session with EPROTO; the next
/// operation finds the session gone (EIO), and a read of a handle the
/// failed session forgot is refused as unknown (EBADF).
pub(crate) fn malformed_response_fails_terminally() {
    terminal_failure(
        |peer| {
            let request = expect_request(peer, protocol::TLShareOperationLookup as u64);
            let mut answer = response(&request);
            put_u32(&mut answer, 0, 0);
            peer.write_all(&answer).unwrap();
        },
        |reader| {
            assert_eq!(code(reader.stat(b"/file").failure), Some(libc::EPROTO));
            assert_eq!(code(reader.stat(b"/file").failure), Some(libc::EIO));
            let read = reader.read(123, 0, 1).err().map(|(code, _)| code);
            assert_eq!(read, Some(libc::EBADF));
        },
    );
}

/// Losing any part of a TCP read or write exchange, before its response, in
/// its data or before a write's commit answer, ends the session without
/// claiming that the authenticated server reported its end. A loss the
/// reader reads is the transport's end (ECONNRESET); a write the server
/// took whose answer is lost is in doubt (EPROTO). The next operation finds
/// the session gone (EIO).
pub(crate) fn tcp_data_loss_does_not_report_server_termination() {
    POLL_MILLISECONDS.store(60_000, Ordering::SeqCst);
    for phase in 0..4 {
        let options = Options::tcp(true);
        let (reader, mut peer) = tcp_session(options);
        let spy = install(Spy::new(options.connection));
        let server = thread::spawn(move || {
            let request = expect_request(&mut peer, protocol::TLShareOperationOpen as u64);
            let mut answer = response(&request);
            put_u64(&mut answer, 24, 17);
            put_u64(&mut answer, 48, 1);
            peer.write_all(&answer).unwrap();
            let operation = if phase < 2 {
                protocol::TLShareOperationRead
            } else {
                protocol::TLShareOperationWrite
            };
            let request = expect_request(&mut peer, operation as u64);
            if phase == 1 || phase == 3 {
                let mut answer = response(&request);
                answer[24..32].copy_from_slice(&request[24..32]);
                answer[40..48].copy_from_slice(&request[48..56]);
                peer.write_all(&answer).unwrap();
            }
            if phase == 3 {
                // The server took the write, but its commit answer is lost.
                let mut header = [0u8; size_of::<protocol::TLShareDataHeader>()];
                peer.read_exact(&mut header).unwrap();
                assert_eq!(u32_at(&header, 32), 1);
                let mut byte = [0u8];
                peer.read_exact(&mut byte).unwrap();
                assert_eq!(&byte, b"x");
            }
            // The end of the stream comes from shutdown(2), which the
            // reader's read must see while its control watch watches the
            // channel. The server's end stays open until the reader is
            // gone, so the end the reader reads is the shutdown's, not a
            // close's.
            peer.shutdown(Shutdown::Both).unwrap();
            peer
        });
        let opened = reader.open(b"/file", true);
        assert!(opened.failure.is_none() && opened.handle == 17);
        if phase < 2 {
            let read = reader.read(17, 0, 1).err().map(|(code, _)| code);
            assert_eq!(read, Some(libc::ECONNRESET), "phase {phase}");
        } else {
            let written = reader.write(17, 0, &[b"x"], 0);
            assert!(!written.success);
            let expected = if phase == 2 {
                libc::ECONNRESET
            } else {
                libc::EPROTO
            };
            assert_eq!(
                written.error,
                Some((expected, Some(AMBIGUOUS.to_owned()))),
                "phase {phase}"
            );
            assert_eq!(written.written.unwrap_or(0), 0);
        }
        assert!(reader.failed());
        assert_eq!(spy.terminal(), 0, "phase {phase}");
        let peer = server.join().unwrap();
        assert_eq!(code(reader.stat(b"/after-loss").failure), Some(libc::EIO));
        reader.invalidate();
        drop(peer);
        assert_eq!(spy.terminal(), 0);
    }
    POLL_MILLISECONDS.store(20, Ordering::SeqCst);
}

/// A READ the server refuses: its refusal fills the READ's first group in
/// place of data and ends the session with the refusal's errno before any
/// data is copied, and a damaged refusal, naming another request or with a
/// wrong checksum, ends it with EPROTO. The handle goes with the session.
pub(crate) fn refused_read_fails_terminally() {
    POLL_MILLISECONDS.store(60_000, Ordering::SeqCst);
    for damage in [Damage::None, Damage::Request, Damage::Checksum] {
        let options = Options::rdma(false);
        let files = vec![File {
            path: b"/file",
            handle: 123,
            size: 4 << 20,
        }];
        let (reader, control) = rdma_session(options, files);
        let endpoint = reader.endpoint();
        let opened = reader.open(b"/file", false);
        assert!(opened.failure.is_none());
        let spy = install(Spy::new(options.connection));
        let status = if damage == Damage::None {
            libc::EACCES
        } else {
            libc::EIO
        };
        endpoint.refuse_next(status as u32, damage);
        let mut output = [0xa5u8; 32];
        let refused = reader
            .read_into(123, 0, &mut output)
            .err()
            .map(|(code, _)| code);
        let expected = if damage == Damage::None {
            libc::EACCES
        } else {
            libc::EPROTO
        };
        assert_eq!(refused, Some(expected));
        assert!(reader.failed());
        assert_eq!((spy.terminal(), spy.credentials()), (1, 0));
        assert_eq!(endpoint.traffic().1, 0, "no data was delivered");
        assert!(output.iter().all(|byte| *byte == 0xa5));
        let next = reader
            .read_into(123, 0, &mut output)
            .err()
            .map(|(code, _)| code);
        assert_eq!(next, Some(libc::EBADF));
        assert!(output.iter().all(|byte| *byte == 0xa5));
        control.assert_closed();
        reader.invalidate();
    }
    POLL_MILLISECONDS.store(20, Ordering::SeqCst);
}

/// A write the server refuses after draining its first window fails with
/// the server's errno, and the session and its lane go on: the next write
/// commits. The performance page counts only the write that committed.
pub(crate) fn rdma_write_refusal_keeps_the_session() {
    let (directory, path) = scratch("page");
    let options = Options::rdma(true);
    let files = vec![File {
        path: b"/file",
        handle: 123,
        size: 0,
    }];
    let (reader, control) = rdma_session_with(options, files, Some(&path));
    let endpoint = reader.endpoint();
    let opened = reader.open(b"/file", true);
    assert!(opened.failure.is_none());
    let spy = install(Spy::new(options.connection));
    let length = 2 * protocol::TLSharePayloadBytes as u64;
    let passes = Arc::new(AtomicU32::new(0));
    {
        let passes = Arc::clone(&passes);
        endpoint.answer_writes(move |write, _, sent, data| {
            // The whole write is one window, its table and data: the answer
            // follows all of it.
            assert_eq!(
                sent,
                1 + length.div_ceil(protocol::TLSharePayloadBytes as u64)
            );
            assert!(data.iter().all(|byte| *byte == 0));
            let mut answer = [0u8; size_of::<protocol::TLShareResponseWire>()];
            put_u32(&mut answer, 0, protocol::TLShareResponseMagic as u32);
            put_u32(&mut answer, 4, protocol::TLShareProtocolVersion as u32);
            put_u64(&mut answer, 16, write.request);
            put_u64(&mut answer, 32, 3);
            if passes.fetch_add(1, Ordering::SeqCst) == 0 {
                put_u32(&mut answer, 8, libc::EACCES as u32);
                return Downlink::last(write.request, true, answer);
            }
            put_u32(&mut answer, 12, protocol::TLShareItemTypeFile as u32);
            put_u64(&mut answer, 24, write.handle);
            put_u64(&mut answer, 40, write.length);
            put_u64(&mut answer, 48, length);
            put_u64(&mut answer, 56, 8192);
            Downlink::last(write.request, false, answer)
        });
    }
    let payload = vec![0u8; length as usize];
    let refused = reader.write(123, 0, &[&payload], 4096);
    assert!(!refused.success);
    assert_eq!(refused.error.map(|(code, _)| code), Some(libc::EACCES));
    assert!(!reader.failed() && spy.terminal() == 0);
    assert_eq!(endpoint.writes(), (1, 3));
    assert_eq!(
        page(&path).map(|(_, read, written)| (read, written)),
        Some((0, 0))
    );
    let committed = reader.write(123, 0, &[&payload], 4096);
    assert!(committed.success && committed.error.is_none());
    assert_eq!(committed.written, Some(length as usize));
    let attributes = committed.attributes.expect("the write's attributes");
    assert_eq!(u64_at(&attributes, 48), length);
    assert!(!reader.failed() && spy.terminal() == 0);
    assert_eq!(endpoint.writes(), (2, 6));
    assert_eq!(
        page(&path).map(|(_, read, written)| (read, written)),
        Some((0, length))
    );
    reader.quiesce();
    control.assert_closed();
    remove_scratch(&directory);
}

/// A read-ahead refill whose second frame fails its checksum, or ends half
/// way through, fails the read that asked for it (EBADMSG, EPROTO) without
/// copying any of it, and ends the session: the next read is refused before
/// any request is sent, its handle gone with the session (EBADF). The failed
/// sessions' resume poll is held off, so none reaches the next case's broker.
pub(crate) fn tcp_read_ahead_rejects_partial_refills() {
    POLL_MILLISECONDS.store(60_000, Ordering::SeqCst);
    const MIB: u64 = 1 << 20;
    let payload = protocol::TLSharePayloadBytes as usize;
    for refill in [Refill::Corrupt, Refill::Cut] {
        let files = TcpFiles::new(256 * MIB + 17);
        // Sixty-three dense reads: the next qualifies for read-ahead.
        for index in 0..63 {
            files.read_pattern(123, index * MIB, payload);
        }
        files.spoil_next_refill(refill);
        let mut output = vec![0x5a; payload];
        let refused = files.reader.read_into(123, 63 * MIB, &mut output).err();
        let expected = match refill {
            Refill::Corrupt => libc::EBADMSG,
            Refill::Cut => libc::EPROTO,
        };
        assert_eq!(refused.map(|(code, _)| code), Some(expected));
        assert!(output.iter().all(|byte| *byte == 0x5a));
        assert!(files.reader.failed());
        let reads = files.reads();
        let next = files.reader.read_into(123, 64 * MIB, &mut output).err();
        assert_eq!(
            next,
            Some((libc::EBADF, Some("unknown remote handle".to_owned())))
        );
        assert_eq!(files.reads(), reads, "nothing more was asked");
        files.stop();
    }
    POLL_MILLISECONDS.store(20, Ordering::SeqCst);
}
