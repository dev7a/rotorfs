//! Metadata and admission over a session: what the reader refuses before it
//! asks the server, request IDs and generations, the lookup's spelling and
//! the share's case behavior, listings, folder change polls, handles and
//! their accounting, and a TCP write's committed prefix. Each server here
//! serves the requests its case expects in order, and any other request
//! aborts the process, so a request the reader should not have sent fails the
//! case where it is sent.
use crate::{
    big_endian::{put_u32, put_u64, u32_at, u64_at},
    broker::{Spy, install},
    core::{Metadata, Operation, Options, Reader},
    hooks::{RESUME_QUEUE, hold_polls, polls},
    peer::{
        File, Session, assert_peer_open, expect_request, next_request, rdma_session, response,
        settle, tcp_session,
    },
    terminal::terminal_failure,
    verbs::seal,
};
use rotorfs_core::protocol;
use rotorfs_core::protocol::Request;
use std::{
    io::{Read, Write},
    net::Shutdown,
    os::{fd::AsRawFd, unix::net::UnixStream},
    thread,
};

const BOM: &[u8] = b"\xef\xbb\xbf";
fn code<T>(failure: Option<(i32, T)>) -> Option<i32> {
    failure.map(|(code, _)| code)
}
/// Answers the next request, an Open, with the file `handle` of `size`
/// bytes and `allocated` bytes of allocation, and returns its request ID.
fn serve_open(peer: &mut UnixStream, handle: u64, size: u64, allocated: u64) -> u64 {
    let request = expect_request(peer, protocol::TLShareOperationOpen as u64);
    let mut answer = response(&request);
    put_u64(&mut answer, 24, handle);
    put_u32(&mut answer, 12, protocol::TLShareItemTypeFile as u32);
    put_u64(&mut answer, 48, size);
    put_u64(&mut answer, 56, allocated);
    peer.write_all(&answer).unwrap();
    u64_at(&request, 16)
}
/// Opens a file the server answers as `handle` of `size` bytes.
fn open(reader: &Reader, handle: u64, size: u64) {
    let opened = reader.open(b"fixture", false);
    assert!(opened.failure.is_none() && opened.handle == handle);
    assert_eq!(u64_at(&opened.records[0], 48), size);
}
/// Waits for the reader to end the channel: it sent nothing more.
fn expect_end(peer: &mut UnixStream) {
    assert!(next_request(peer).is_none(), "the reader asks nothing more");
}

/// A write the reader refuses before it asks the server leaves the channel
/// as it was: a handle it does not know (EBADF), a share it may not write
/// (EROFS), or a range past the largest file offset (EINVAL). Each refusal
/// reports nothing written and nothing charged and keeps the session. An
/// empty write of a known handle has no range to check: it succeeds and
/// charges nothing. A read at the end of the file is refused (EBADF). The
/// next request is the second the reader sends.
pub(crate) fn write_admission_preserves_channel() {
    for writable in [true, false] {
        let (reader, mut peer) = tcp_session(Options::tcp(writable));
        let observed = peer.as_raw_fd();
        let server = thread::spawn(move || {
            assert_eq!(serve_open(&mut peer, 123, 7, 4096), 1);
            assert_eq!(serve_open(&mut peer, 124, 0, 0), 2);
            expect_end(&mut peer);
        });
        open(&reader, 123, 7);
        let refused = |handle, offset, expected| {
            let written = reader.write(handle, offset, &[b"x"], 4096);
            assert!(!written.success);
            assert_eq!(code(written.error), Some(expected), "{handle} at {offset}");
            assert_eq!(written.written.unwrap_or(0), 0);
            assert!(written.charge.is_none() && written.attributes.is_none());
            assert!(!reader.failed());
        };
        if writable {
            refused(999, 0, libc::EBADF);
            refused(123, i64::MAX as u64, libc::EINVAL);
            refused(123, u64::MAX, libc::EINVAL);
            let empty = reader.write(123, u64::MAX, &[], 4096);
            assert!(empty.success && empty.error.is_none());
            assert_eq!(empty.written.unwrap_or(0), 0);
            assert!(empty.charge.is_none() && empty.attributes.is_none());
            assert_eq!(reader.committed(), 0);
        } else {
            refused(123, 0, libc::EROFS);
        }
        assert_eq!(code(reader.read(123, 7, 1).err()), Some(libc::EBADF));
        assert_peer_open(observed);
        open(&reader, 124, 0);
        reader.invalidate();
        server.join().unwrap();
    }
}

/// A read the reader refuses before it asks the server keeps the session
/// and leaves the buffer untouched: an unknown handle, no buffer, an offset
/// past the end, a range past the end, an offset that overflows and a
/// length that does (EBADF). The next request is the second the reader
/// sends. A cached cell whose payload length native storage no longer
/// holds as written is refused before anything is copied or asked: the
/// session ends (EPROTO) and reports once.
pub(crate) fn read_admission_and_invalid_cells() {
    let (reader, mut peer) = tcp_session(Options::tcp(true));
    let observed = peer.as_raw_fd();
    let server = thread::spawn(move || {
        assert_eq!(serve_open(&mut peer, 123, 32, 0), 1);
        assert_eq!(serve_open(&mut peer, 124, 0, 0), 2);
        expect_end(&mut peer);
    });
    open(&reader, 123, 32);
    let mut bytes = [0xa5u8; 32];
    for (handle, offset, length, buffer) in [
        (999, 0, 1, true),
        (123, 0, 1, false),
        (123, 33, 0, true),
        (123, 31, 2, true),
        (123, u64::MAX, 2, true),
        (123, 1, usize::MAX, true),
    ] {
        let at = if buffer {
            bytes.as_mut_ptr()
        } else {
            std::ptr::null_mut()
        };
        // SAFETY: each read is refused before it writes; the buffer holds 32
        // bytes for any that is not.
        let refused = unsafe { reader.read_raw(handle, offset, at, length) };
        assert_eq!(
            code(refused.err()),
            Some(libc::EBADF),
            "{handle} at {offset}"
        );
        assert!(!reader.failed());
        assert!(bytes.iter().all(|byte| *byte == 0xa5));
    }
    assert_peer_open(observed);
    open(&reader, 124, 0);
    reader.invalidate();
    server.join().unwrap();

    let resume_polls = hold_polls();
    for invalid in [0, 7, protocol::TLShareCellPayloadBytes as u32 + 1, u32::MAX] {
        let options = Options::rdma(false);
        let files = vec![File {
            path: b"/file",
            handle: 123,
            size: 32,
        }];
        let Session {
            reader,
            control,
            folder,
            endpoint,
            ..
        } = rdma_session(options, files);
        assert_eq!(reader.open(b"/file", false).handle, 123);
        assert!(reader.read(123, 0, 32).is_ok());
        settle(&[&reader], &[endpoint]);
        let spy = install(Spy::new(options.connection));
        // The READ's one DATA cell, where the Agent handed it over: in the
        // slot of the link's slab that the region names for the slot a
        // cache bank's table holds. The payload length in its header.
        let cell = endpoint.delivered().last().expect("the READ's cell").1;
        folder.rewrite(cell, 40, &invalid.to_be_bytes());
        let controls = endpoint.controls();
        let mut output = [0xa5u8; 32];
        let refused = reader.read_into(123, 8, &mut output[..1]).err();
        assert_eq!(
            code(refused),
            Some(libc::EPROTO),
            "payload length {invalid}"
        );
        assert!(reader.failed());
        assert_eq!((spy.terminal(), spy.credentials()), (1, 0));
        assert!(output.iter().all(|byte| *byte == 0xa5));
        assert_eq!(endpoint.controls(), controls, "nothing was asked");
        control.assert_closed();
        reader.invalidate();
        assert_eq!(
            polls(&reader.queue(RESUME_QUEUE)),
            (1, 0),
            "payload length {invalid}"
        );
    }
    drop(resume_polls);
}

/// A lookup's canonical name is checked as Foundation reads it: a name that
/// is a byte-order mark alone, or one before "." or "..", reads as an empty
/// or dot name and ends the session (EPROTO). Any other name keeps its mark
/// and comes back byte for byte, a second mark included, and so does the
/// share root's own name. The failed sessions' resume poll is held, so none
/// reaches the next case's broker.
pub(crate) fn lookup_bom_semantics() {
    let resume_polls = hold_polls();
    let names: [Vec<u8>; 6] = [
        BOM.to_vec(),
        [BOM, b"."].concat(),
        [BOM, b".."].concat(),
        [BOM, b"file"].concat(),
        [BOM, BOM].concat(),
        BOM.to_vec(),
    ];
    for (index, name) in names.into_iter().enumerate() {
        let (reader, mut peer) = tcp_session(Options::tcp(true));
        let served = name.clone();
        let server = thread::spawn(move || {
            let request = expect_request(&mut peer, protocol::TLShareOperationLookup as u64);
            let mut answer = response(&request);
            put_u32(&mut answer, 108, served.len() as u32);
            peer.write_all(&answer).unwrap();
            peer.write_all(&served).unwrap();
            peer
        });
        let item = reader.stat(if index == 5 { b"" } else { b"name" });
        let _peer = server.join().unwrap();
        if index < 3 {
            assert_eq!(code(item.failure), Some(libc::EPROTO), "name {index}");
            assert!(reader.failed());
        } else {
            assert!(item.failure.is_none(), "name {index}");
            assert_eq!(item.names, [Some(name)]);
            assert!(!reader.failed());
        }
        reader.invalidate();
        let failed = usize::from(index < 3);
        assert_eq!(
            polls(&reader.queue(RESUME_QUEUE)),
            (failed, 0),
            "name {index}"
        );
    }
    drop(resume_polls);
}

/// The names a listing case's server answers with: valid ones, a mark that
/// stays part of its name among them, or a valid name and then one that
/// Foundation reads as a dot name or as none.
fn listing_names(fault: u8) -> Vec<Vec<u8>> {
    let last = match fault {
        0 => [BOM, b"file"].concat(),
        1 => [BOM, b"."].concat(),
        2 => BOM.to_vec(),
        _ => [BOM, b".."].concat(),
    };
    let mut names = vec![b"x".to_vec()];
    if fault == 0 {
        names.push("é".as_bytes().to_vec());
    }
    names.push(last);
    names
}
/// A listing projects every field of each entry with its name, byte for
/// byte, a leading byte-order mark included, and the directory's own
/// attributes and generation. An entry named as a dot name by Foundation's
/// reading, a byte-order mark before "." or "..", or a mark alone, ends the
/// session (EPROTO) and reports once; the caller is handed neither the
/// listing's generation nor the directory's attributes.
pub(crate) fn listing_projection_and_partial_failure() {
    let resume_polls = hold_polls();
    for fault in 0..4 {
        let options = Options::tcp(true);
        let (reader, mut peer) = tcp_session(options);
        let spy = install(Spy::new(options.connection));
        let server = thread::spawn(move || {
            let request = expect_request(&mut peer, protocol::TLShareOperationList as u64);
            let mut payload = Vec::new();
            for (index, name) in listing_names(fault).into_iter().enumerate() {
                let index = index as u64;
                let mut entry = vec![0u8; size_of::<protocol::TLShareDirectoryEntryWire>()];
                put_u32(&mut entry, 0, protocol::TLShareDirectoryMagic as u32);
                put_u32(&mut entry, 4, protocol::TLShareItemTypeFile as u32);
                put_u32(&mut entry, 8, (0o640 + index) as u32);
                put_u32(&mut entry, 12, name.len() as u32);
                put_u32(&mut entry, 16, (501 + index) as u32);
                put_u32(&mut entry, 20, (20 + index) as u32);
                put_u32(&mut entry, 24, (3 + index) as u32);
                put_u64(&mut entry, 32, 1000 + index);
                put_u64(&mut entry, 40, 4096 + index);
                put_u64(&mut entry, 48, 300 + index);
                put_u64(&mut entry, 56, 200);
                put_u64(&mut entry, 64, (-50 - index as i64) as u64);
                put_u32(&mut entry, 72, (987_654_321 - index as i32) as u32);
                payload.extend_from_slice(&entry);
                payload.extend_from_slice(&name);
            }
            let mut answer = response(&request);
            put_u32(&mut answer, 12, protocol::TLShareItemTypeDirectory as u32);
            put_u64(&mut answer, 64, 200);
            put_u64(&mut answer, 32, 57);
            put_u32(&mut answer, 108, payload.len() as u32);
            peer.write_all(&answer).unwrap();
            peer.write_all(&payload).unwrap();
            peer
        });
        let listed = reader.operation(Operation {
            request: Request {
                operation: protocol::TLShareOperationList,
                ..Request::default()
            },
            path: b"dir",
            directory_attributes: true,
            ..Operation::default()
        });
        let _peer = server.join().unwrap();
        if fault == 0 {
            assert!(listed.failure.is_none());
            assert_eq!(listed.generation, 57);
            let directory = listed.directory.expect("the directory's attributes");
            assert_eq!(u64_at(&directory, 64), 200);
            let names: Vec<_> = listing_names(0).into_iter().map(Some).collect();
            assert_eq!(listed.names, names);
            assert_eq!(listed.records.len(), 3);
            for (index, entry) in listed.records.iter().enumerate() {
                let index = index as u64;
                assert_eq!(
                    u32_at(entry, 12) as u64,
                    protocol::TLShareItemTypeFile as u64
                );
                assert_eq!(u32_at(entry, 80) as u64, 0o640 + index);
                assert_eq!(u32_at(entry, 84) as u64, 501 + index);
                assert_eq!(u32_at(entry, 88) as u64, 20 + index);
                assert_eq!(u32_at(entry, 92) as u64, 3 + index);
                assert_eq!(u64_at(entry, 48), 1000 + index);
                assert_eq!(u64_at(entry, 56), 4096 + index);
                assert_eq!(u64_at(entry, 64), 300 + index);
                assert_eq!(u64_at(entry, 72), 200);
                assert_eq!(u64_at(entry, 96) as i64, -50 - index as i64);
                assert_eq!(u32_at(entry, 104) as i32, 987_654_321 - index as i32);
            }
            assert!(!reader.failed() && spy.terminal() == 0);
        } else {
            assert_eq!(code(listed.failure), Some(libc::EPROTO), "fault {fault}");
            assert!(listed.generation == 0 && listed.directory.is_none());
            assert!(reader.failed() && spy.terminal() == 1);
        }
        reader.invalidate();
        let failed = usize::from(fault != 0);
        assert_eq!(
            polls(&reader.queue(RESUME_QUEUE)),
            (failed, 0),
            "fault {fault}"
        );
    }
    drop(resume_polls);
}

/// A handle's metadata in order, one request ID after another: an open for
/// writing, a truncate of the handle and one of a path, each releasing the
/// allocation below what its caller last saw, stats of the handle, a close
/// the server refuses (EIO), which keeps the session, and one it accepts,
/// after which the handle is unknown (EBADF) without a request. StatFS
/// reports the totals, the allocation unit, the growth committed and the
/// allocation released.
pub(crate) fn handle_lifecycle_and_accounting() {
    let (reader, mut peer) = tcp_session(Options::tcp(true));
    let server = thread::spawn(move || {
        let operations = [
            protocol::TLShareOperationOpen,
            protocol::TLShareOperationTruncate,
            protocol::TLShareOperationTruncate,
            protocol::TLShareOperationStat,
            protocol::TLShareOperationClose,
            protocol::TLShareOperationStat,
            protocol::TLShareOperationClose,
            protocol::TLShareOperationStatFS,
        ];
        for (index, operation) in operations.into_iter().enumerate() {
            let request = expect_request(&mut peer, operation as u64);
            assert_eq!(u64_at(&request, 16), index as u64 + 1);
            if index == 0 {
                assert_eq!(
                    u32_at(&request, 12) as u64,
                    protocol::TLShareRequestFlagOpenRead as u64
                        | protocol::TLShareRequestFlagOpenWrite as u64
                );
            }
            if index == 1 {
                assert_eq!(u64_at(&request, 48), 13);
            }
            let handle = if matches!(index, 0 | 2 | 7) { 0 } else { 91 };
            assert_eq!(u64_at(&request, 24), handle, "request {index}");
            let mut answer = response(&request);
            put_u32(&mut answer, 12, protocol::TLShareItemTypeFile as u32);
            put_u64(&mut answer, 24, 91);
            let size = [8192, 13, 0, 31, 32, 32, 32, 32][index];
            put_u64(&mut answer, 48, size);
            let allocated = match index {
                1 => 4096,
                2 => 0,
                _ => 8192,
            };
            put_u64(&mut answer, 56, allocated);
            if index == 4 {
                put_u32(&mut answer, 8, libc::EIO as u32);
            }
            if index == 7 {
                put_u32(&mut answer, 80, protocol::TLShareCaseSensitive as u32);
                put_u64(&mut answer, 112, 100_000);
                put_u64(&mut answer, 120, 90_000);
            }
            peer.write_all(&answer).unwrap();
        }
        expect_end(&mut peer);
    });
    let opened = reader.open(b"file", true);
    assert!(opened.failure.is_none() && opened.handle == 91);
    assert_eq!(u64_at(&opened.records[0], 48), 8192);
    let truncated = reader.truncate_handle(91, 13, 8192);
    assert_eq!(u64_at(&truncated.records[0], 48), 13);
    assert_eq!(reader.released(), 4096);
    let truncated = reader.truncate_path(b"other", 0, 4096);
    assert_eq!(u64_at(&truncated.records[0], 48), 0);
    assert_eq!(reader.released(), 8192);
    assert_eq!(u64_at(&reader.stat_handle(91).records[0], 48), 31);
    assert_eq!(code(reader.close(91).failure), Some(libc::EIO));
    assert!(!reader.failed());
    assert_eq!(u64_at(&reader.stat_handle(91).records[0], 48), 32);
    assert!(reader.close(91).failure.is_none());
    assert_eq!(code(reader.stat_handle(91).failure), Some(libc::EBADF));
    assert!(!reader.failed());
    let sample = reader.statfs();
    assert!(sample.failure.is_none());
    assert_eq!(
        (sample.total, sample.free, sample.block),
        (100_000, 90_000, 8192)
    );
    assert_eq!((sample.committed, sample.released), (0, 8192));
    reader.invalidate();
    server.join().unwrap();
}

/// A file's creation answers the handle the server opened the new file
/// with, which the reader knows from then on as an opened file's: a stat
/// and a close of it are asked by handle with no Open before them, and
/// after the close it is unknown (EBADF) without a request.
pub(crate) fn creation_answers_its_handle() {
    let (reader, mut peer) = tcp_session(Options::tcp(true));
    let server = thread::spawn(move || {
        let request = expect_request(&mut peer, protocol::TLShareOperationCreateFile as u64);
        assert_eq!(u32_at(&request, 56), 0o444);
        let mut answer = response(&request);
        put_u64(&mut answer, 24, 77);
        put_u64(&mut answer, 64, 123);
        put_u32(&mut answer, 12, protocol::TLShareItemTypeFile as u32);
        put_u32(&mut answer, 80, 0o444);
        peer.write_all(&answer).unwrap();
        for operation in [
            protocol::TLShareOperationStat,
            protocol::TLShareOperationClose,
        ] {
            let request = expect_request(&mut peer, operation as u64);
            assert_eq!((u64_at(&request, 24), u32_at(&request, 60)), (77, 0));
            let mut answer = response(&request);
            put_u64(&mut answer, 64, 123);
            put_u32(&mut answer, 12, protocol::TLShareItemTypeFile as u32);
            peer.write_all(&answer).unwrap();
        }
        expect_end(&mut peer);
    });
    let created = reader.metadata(
        Request {
            operation: protocol::TLShareOperationCreateFile,
            mode: 0o444,
            ..Request::default()
        },
        b"made",
        b"",
    );
    assert!(created.failure.is_none() && created.handle == 77);
    assert!(reader.stat_handle(77).failure.is_none());
    assert!(reader.close(77).failure.is_none());
    assert_eq!(code(reader.stat_handle(77).failure), Some(libc::EBADF));
    assert!(!reader.failed());
    reader.invalidate();
    server.join().unwrap();
}

/// Each metadata request takes the next request ID, and a response's
/// generation becomes the session's, unless the server refused the
/// request (ENOENT), which keeps the generation and the session. A response
/// whose payload is longer than any listing ends the session before any of
/// it is read or allocated (EPROTO).
pub(crate) fn metadata_request_generation_and_refusal() {
    let (reader, mut peer) = tcp_session(Options::tcp(true));
    let server = thread::spawn(move || {
        for index in 0..3u64 {
            let request = expect_request(&mut peer, protocol::TLShareOperationLookup as u64);
            assert_eq!(u64_at(&request, 16), index + 1);
            let mut answer = response(&request);
            put_u64(&mut answer, 32, 501 + index);
            put_u32(&mut answer, 12, protocol::TLShareItemTypeDirectory as u32);
            put_u64(&mut answer, 64, 1);
            if index == 1 {
                put_u32(&mut answer, 8, libc::ENOENT as u32);
            }
            peer.write_all(&answer).unwrap();
        }
        expect_end(&mut peer);
    });
    assert!(reader.stat(b"").failure.is_none());
    assert_eq!(reader.generation(), 501);
    assert_eq!(code(reader.stat(b"missing").failure), Some(libc::ENOENT));
    assert_eq!(reader.generation(), 501);
    assert!(!reader.failed());
    assert!(reader.stat(b"").failure.is_none());
    assert_eq!(reader.generation(), 503);
    reader.invalidate();
    server.join().unwrap();

    terminal_failure(
        |peer| {
            let request = expect_request(peer, protocol::TLShareOperationLookup as u64);
            let mut answer = response(&request);
            put_u32(
                &mut answer,
                108,
                protocol::TLShareMaximumDirectoryBytes as u32 + 1,
            );
            peer.write_all(&answer).unwrap();
            // Nothing follows: a reader that read on would find the end, a
            // loss of the transport rather than the server's refusal.
            peer.shutdown(Shutdown::Write).unwrap();
        },
        |reader| {
            assert_eq!(code(reader.stat(b"").failure), Some(libc::EPROTO));
        },
    );
}

/// A Changes poll (share opcode 16) names the journal in its handle and the
/// cursor in its generation, with no path, and a reply's generation becomes
/// the session's. The server's refusal (ENOTSUP) keeps the session; a reply
/// with entries, a plain one and a subtree's with its name, and a Reset are
/// folder changes. A reply no server sends ends the session (EPROTO) and
/// reports once: one with no journal, a mode bit besides Reset, entries
/// that do not fill the payload, more than TLShareMaximumChanges entries, a
/// Reset with entries, an entry flag besides Subtree, or a subtree's name
/// that is not one component.
pub(crate) fn changes_poll_protocol() {
    fn poll(reader: &Reader) -> Metadata {
        reader.metadata(
            Request {
                operation: protocol::TLShareOperationChanges,
                handle: 7,
                generation: 9,
                ..Request::default()
            },
            b"",
            b"",
        )
    }
    let (reader, mut peer) = tcp_session(Options::tcp(true));
    let server = thread::spawn(move || {
        let (request, paths) = next_request(&mut peer).expect("a request");
        assert_eq!(
            u32_at(&request, 8) as u64,
            protocol::TLShareOperationChanges as u64
        );
        assert_eq!(u32_at(&request, 12), 0);
        assert_eq!((u64_at(&request, 24), u64_at(&request, 32)), (7, 9));
        assert!(request[40..68].iter().all(|b| *b == 0));
        assert!(paths.is_empty());
        let mut answer = response(&request);
        put_u32(&mut answer, 8, libc::ENOTSUP as u32);
        peer.write_all(&answer).unwrap();
        for (index, reset) in [false, true].into_iter().enumerate() {
            let request = expect_request(&mut peer, protocol::TLShareOperationChanges as u64);
            let mut answer = response(&request);
            put_u64(&mut answer, 24, 7);
            put_u64(&mut answer, 32, 601 + index as u64);
            put_u64(&mut answer, 40, 12);
            if reset {
                put_u32(&mut answer, 80, protocol::TLShareChangesReset as u32);
                peer.write_all(&answer).unwrap();
            } else {
                // A plain entry, and a subtree's with its name.
                let payload = [
                    &5u64.to_be_bytes()[..],
                    &[0; 8],
                    &6u64.to_be_bytes(),
                    &(protocol::TLShareChangeSubtree as u32).to_be_bytes(),
                    &4u32.to_be_bytes(),
                    b"gone",
                ]
                .concat();
                put_u64(&mut answer, 48, 2);
                put_u32(&mut answer, 108, payload.len() as u32);
                peer.write_all(&answer).unwrap();
                peer.write_all(&payload).unwrap();
            }
        }
        expect_end(&mut peer);
    });
    assert_eq!(code(poll(&reader).failure), Some(libc::ENOTSUP));
    assert!(!reader.failed());
    for generation in [601, 602] {
        let changes = poll(&reader);
        assert!(changes.failure.is_none());
        assert_eq!(changes.kind, 4);
        assert!(changes.records.is_empty());
        assert_eq!(reader.generation(), generation);
        assert!(!reader.failed());
    }
    reader.invalidate();
    server.join().unwrap();

    for fault in 0..7u64 {
        terminal_failure(
            move |peer| {
                let request = expect_request(peer, protocol::TLShareOperationChanges as u64);
                let mut answer = response(&request);
                put_u64(&mut answer, 24, if fault == 0 { 0 } else { 7 });
                put_u64(&mut answer, 40, 12);
                // Fault 2's payload is one plain entry for a count of two.
                let (mode, count, entries) = match fault {
                    0 => (0, 0, 0),
                    1 => (2, 0, 0),
                    2 => (0, 2, 1),
                    3 => (
                        0,
                        protocol::TLShareMaximumChanges as u64 + 1,
                        protocol::TLShareMaximumChanges as u64 + 1,
                    ),
                    4 => (protocol::TLShareChangesReset as u64, 1, 1),
                    _ => (0, 1, 1),
                };
                let mut payload = vec![0; 16 * entries as usize];
                match fault {
                    // An entry flag besides Subtree and Gone.
                    5 => payload[11] = 4,
                    // A subtree named "..".
                    6 => {
                        payload[11] = protocol::TLShareChangeSubtree as u8;
                        payload[15] = 2;
                        payload.extend_from_slice(b"..");
                    }
                    _ => {}
                }
                put_u32(&mut answer, 80, mode as u32);
                put_u64(&mut answer, 48, count);
                put_u32(&mut answer, 108, payload.len() as u32);
                peer.write_all(&answer).unwrap();
                peer.write_all(&payload).unwrap();
            },
            |reader| {
                assert_eq!(
                    code(poll(reader).failure),
                    Some(libc::EPROTO),
                    "fault {fault}"
                );
            },
        );
    }
}

/// A path the protocol cannot carry, one with a NUL or one longer than
/// TLShareMaximumPathBytes, is refused (EINVAL) before any request, as a
/// lookup's path or a rename's second path, and keeps the session: the next
/// request is the reader's first.
pub(crate) fn invalid_request_paths_do_not_consume_channel() {
    let (reader, mut peer) = tcp_session(Options::tcp(true));
    let server = thread::spawn(move || {
        let request = expect_request(&mut peer, protocol::TLShareOperationLookup as u64);
        assert_eq!(u64_at(&request, 16), 1);
        assert_eq!((u32_at(&request, 60), u32_at(&request, 64)), (0, 0));
        let mut answer = response(&request);
        put_u32(&mut answer, 12, protocol::TLShareItemTypeDirectory as u32);
        put_u64(&mut answer, 64, 1);
        peer.write_all(&answer).unwrap();
        expect_end(&mut peer);
    });
    let long = vec![b'a'; protocol::TLShareMaximumPathBytes as usize + 1];
    for path in [&b"x\0y"[..], &long] {
        assert_eq!(code(reader.stat(path).failure), Some(libc::EINVAL));
        assert!(!reader.failed());
        assert_eq!(code(reader.rename(b"a", path).failure), Some(libc::EINVAL));
        assert!(!reader.failed());
    }
    assert!(reader.stat(b"").failure.is_none());
    assert!(!reader.failed());
    reader.invalidate();
    server.join().unwrap();
}

/// A TCP write the server commits only in part reports the prefix it
/// committed, its attributes and the allocation it charged. A file refusal
/// (ENOSPC) keeps the session, whose next request is answered; a refusal
/// that leaves the stream in doubt (EBADMSG) ends it; and a prefix longer
/// than the write ends it too (EPROTO), reporting nothing written or
/// charged.
pub(crate) fn tcp_committed_prefix_accounting() {
    let resume_polls = hold_polls();
    for fault in 0..3 {
        let (reader, mut peer) = tcp_session(Options::tcp(true));
        let server = thread::spawn(move || {
            assert_eq!(serve_open(&mut peer, 91, 0, 0), 1);
            let request = expect_request(&mut peer, protocol::TLShareOperationWrite as u64);
            let mut answer = response(&request);
            answer[24..32].copy_from_slice(&request[24..32]);
            answer[40..48].copy_from_slice(&request[48..56]);
            peer.write_all(&answer).unwrap();
            let mut header = [0u8; size_of::<protocol::TLShareDataHeader>()];
            peer.read_exact(&mut header).unwrap();
            assert_eq!(u32_at(&header, 32), 37);
            peer.read_exact(&mut [0u8; 37]).unwrap();
            let status = if fault == 1 {
                libc::EBADMSG
            } else {
                libc::ENOSPC
            };
            put_u32(&mut answer, 8, status as u32);
            put_u64(&mut answer, 40, if fault == 2 { 38 } else { 13 });
            put_u64(&mut answer, 48, 13);
            put_u64(&mut answer, 56, 4096);
            put_u32(&mut answer, 12, protocol::TLShareItemTypeFile as u32);
            peer.write_all(&answer).unwrap();
            if fault == 0 {
                // A file refusal leaves the stream usable for the next request.
                let request = expect_request(&mut peer, protocol::TLShareOperationStat as u64);
                answer[16..24].copy_from_slice(&request[16..24]);
                put_u32(&mut answer, 8, 0);
                peer.write_all(&answer).unwrap();
            }
            peer
        });
        let opened = reader.open(b"file", true);
        assert!(opened.failure.is_none() && opened.handle == 91);
        let written = reader.write(91, 0, &[&[0u8; 37]], 0);
        assert!(!written.success);
        let expected = [libc::ENOSPC, libc::EBADMSG, libc::EPROTO][fault];
        assert_eq!(code(written.error), Some(expected), "fault {fault}");
        assert_eq!(reader.failed(), fault != 0);
        if fault == 2 {
            assert_eq!(written.written.unwrap_or(0), 0);
            assert!(written.attributes.is_none());
            assert_eq!(reader.committed(), 0);
        } else {
            assert_eq!(written.written, Some(13));
            let attributes = written.attributes.expect("the prefix's attributes");
            assert_eq!(u64_at(&attributes, 48), 13);
            assert_eq!(reader.committed(), 4096);
        }
        if fault == 0 {
            let stat = reader.stat_handle(91);
            assert!(stat.failure.is_none());
            assert_eq!(u64_at(&stat.records[0], 48), 13);
        }
        let _peer = server.join().unwrap();
        reader.invalidate();
        let failed = usize::from(fault != 0);
        assert_eq!(
            polls(&reader.queue(RESUME_QUEUE)),
            (failed, 0),
            "fault {fault}"
        );
    }
    drop(resume_polls);
}

/// A TCP write of several ranges is one TLS Write per range. When a later
/// range commits a prefix and answers without attributes, the write reports
/// none, not the earlier range's, which no longer describe the file; it
/// reports both ranges' committed bytes, and the session goes on.
pub(crate) fn tcp_ranges_report_the_last_committed_attributes() {
    let resume_polls = hold_polls();
    let (reader, mut peer) = tcp_session(Options::tcp(true));
    let server = thread::spawn(move || {
        assert_eq!(serve_open(&mut peer, 91, 0, 0), 1);
        for (offset, length, committed) in [(0_u64, 4_u64, 4_u64), (100, 6, 3)] {
            let request = expect_request(&mut peer, protocol::TLShareOperationWrite as u64);
            assert_eq!(
                (u64_at(&request, 40), u64_at(&request, 48)),
                (offset, length)
            );
            let mut answer = response(&request);
            answer[24..32].copy_from_slice(&request[24..32]);
            answer[40..48].copy_from_slice(&request[48..56]);
            peer.write_all(&answer).unwrap();
            let mut header = [0u8; size_of::<protocol::TLShareDataHeader>()];
            peer.read_exact(&mut header).unwrap();
            peer.read_exact(&mut vec![0u8; length as usize]).unwrap();
            put_u64(&mut answer, 40, committed);
            if committed == length {
                put_u32(&mut answer, 12, protocol::TLShareItemTypeFile as u32);
                put_u64(&mut answer, 48, 4);
                put_u64(&mut answer, 56, 4096);
            } else {
                // A partial commit whose stat failed: no attributes.
                put_u32(&mut answer, 8, libc::ENOSPC as u32);
            }
            peer.write_all(&answer).unwrap();
        }
        peer
    });
    let opened = reader.open(b"file", true);
    assert!(opened.failure.is_none() && opened.handle == 91);
    let ranges = [
        protocol::WriteExtent {
            offset: 0,
            length: 4,
        },
        protocol::WriteExtent {
            offset: 100,
            length: 6,
        },
    ];
    let written = reader.write_ranges(91, &ranges, &[&[7u8; 10]], 0);
    assert!(!written.success);
    assert_eq!(code(written.error), Some(libc::ENOSPC));
    assert_eq!(written.written, Some(7));
    assert!(
        written.attributes.is_none(),
        "the first range's attributes are stale"
    );
    assert!(!reader.failed());
    let _peer = server.join().unwrap();
    reader.invalidate();
    assert_eq!(polls(&reader.queue(RESUME_QUEUE)), (0, 0));
    drop(resume_polls);
}

/// A lookup reports the server's spelling of the name; an empty spelling,
/// one with a path separator's escape, a NUL or bytes that are not UTF-8
/// ends the session (EPROTO), and so does one longer than NAME_MAX bytes as
/// it comes, a byte-order mark counted with the rest. StatFS reports the
/// share's case behavior, which is sensitive or insensitive and preserving:
/// none ends the session, and so does a later answer that changes it. The
/// failed sessions' resume poll is held, so none reaches the next case's
/// broker.
pub(crate) fn lookup_spelling_and_case_protocol() {
    let resume_polls = hold_polls();
    let limit = protocol::NAME_MAX as usize;
    let names: [(Vec<u8>, bool); 9] = [
        (b"MiXeD".to_vec(), true),
        (vec![b'a'; limit], true),
        ([BOM, &vec![b'a'; limit - BOM.len()]].concat(), true),
        (b"".to_vec(), false),
        (b"../escape".to_vec(), false),
        (b"x\0y".to_vec(), false),
        (b"\xff".to_vec(), false),
        (vec![b'a'; limit + 1], false),
        ([BOM, &vec![b'a'; limit + 1 - BOM.len()]].concat(), false),
    ];
    for (index, (name, accepted)) in names.into_iter().enumerate() {
        let (reader, mut peer) = tcp_session(Options::tcp(true));
        let served = name.clone();
        let server = thread::spawn(move || {
            let request = expect_request(&mut peer, protocol::TLShareOperationLookup as u64);
            let mut answer = response(&request);
            put_u64(&mut answer, 64, 7);
            put_u32(&mut answer, 12, protocol::TLShareItemTypeFile as u32);
            put_u32(&mut answer, 108, served.len() as u32);
            peer.write_all(&answer).unwrap();
            peer.write_all(&served).unwrap();
            peer
        });
        let item = reader.stat(b"mixed");
        let _peer = server.join().unwrap();
        if accepted {
            assert!(item.failure.is_none(), "name {index}");
            assert_eq!(item.names, [Some(name)]);
            assert!(!reader.failed());
        } else {
            assert_eq!(code(item.failure), Some(libc::EPROTO), "name {index}");
            assert!(reader.failed());
        }
        reader.invalidate();
        let failed = usize::from(!accepted);
        assert_eq!(
            polls(&reader.queue(RESUME_QUEUE)),
            (failed, 0),
            "name {index}"
        );
    }
    for format in 0..=protocol::TLShareCaseInsensitivePreserving {
        let (reader, mut peer) = tcp_session(Options::tcp(true));
        let server = thread::spawn(move || {
            for attempt in 0..if format == 0 { 1 } else { 2 } {
                let request = expect_request(&mut peer, protocol::TLShareOperationStatFS as u64);
                let mut answer = response(&request);
                let reported = match (attempt, format) {
                    (0, _) => format,
                    (_, protocol::TLShareCaseSensitive) => {
                        protocol::TLShareCaseInsensitivePreserving
                    }
                    _ => protocol::TLShareCaseSensitive,
                };
                put_u32(&mut answer, 80, reported as u32);
                put_u64(&mut answer, 112, 4096);
                peer.write_all(&answer).unwrap();
            }
            peer
        });
        let first = reader.statfs();
        if format == 0 {
            assert_eq!(code(first.failure), Some(libc::EPROTO));
        } else {
            assert!(first.failure.is_none());
            assert_eq!(u64::from(reader.case_format()), format as u64);
            assert_eq!(code(reader.statfs().failure), Some(libc::EPROTO));
        }
        assert!(reader.failed(), "format {format}");
        let _peer = server.join().unwrap();
        reader.invalidate();
        assert_eq!(
            polls(&reader.queue(RESUME_QUEUE)),
            (1, 0),
            "format {format}"
        );
    }
    drop(resume_polls);
}

/// A stat of an open handle asks for the object, not its name: an unknown
/// handle is refused without a request (EBADF), and a known one is asked by
/// handle with no path. Its answer refreshes the size reads are bounded by:
/// the bytes the file grew by are read, and a read at the new end is
/// refused (EBADF) without a request.
pub(crate) fn handle_stat_refreshes_reader_bounds() {
    let (reader, mut peer) = tcp_session(Options::tcp(true));
    assert_eq!(code(reader.stat_handle(0).failure), Some(libc::EBADF));
    let server = thread::spawn(move || {
        let request = expect_request(&mut peer, protocol::TLShareOperationOpen as u64);
        let mut answer = response(&request);
        put_u64(&mut answer, 24, 77);
        put_u64(&mut answer, 64, 123);
        put_u32(&mut answer, 12, protocol::TLShareItemTypeFile as u32);
        put_u64(&mut answer, 48, 4);
        put_u64(&mut answer, 56, 4096);
        peer.write_all(&answer).unwrap();
        let request = expect_request(&mut peer, protocol::TLShareOperationStat as u64);
        assert_eq!((u64_at(&request, 24), u32_at(&request, 60)), (77, 0));
        let mut answer = response(&request);
        put_u64(&mut answer, 64, 123);
        put_u32(&mut answer, 12, protocol::TLShareItemTypeFile as u32);
        put_u64(&mut answer, 48, 8);
        put_u64(&mut answer, 56, 8192);
        peer.write_all(&answer).unwrap();
        let request = expect_request(&mut peer, protocol::TLShareOperationRead as u64);
        let (offset, length) = (u64_at(&request, 40), u64_at(&request, 48));
        assert!(offset == 4 && length >= 4);
        let mut answer = response(&request);
        answer[24..32].copy_from_slice(&request[24..32]);
        put_u64(&mut answer, 40, 4);
        peer.write_all(&answer).unwrap();
        let payload = [0x5c; 4];
        let mut header = [0u8; size_of::<protocol::TLShareDataHeader>()];
        put_u32(&mut header, 0, protocol::TLShareDataMagic as u32);
        put_u32(&mut header, 4, protocol::TLShareProtocolVersion as u32);
        header[8..16].copy_from_slice(&request[16..24]);
        put_u64(&mut header, 24, 4);
        put_u32(&mut header, 32, 4);
        seal(&mut header, &payload);
        peer.write_all(&header).unwrap();
        peer.write_all(&payload).unwrap();
        expect_end(&mut peer);
    });
    let opened = reader.open(b"old-name", true);
    assert!(opened.failure.is_none() && opened.handle == 77);
    let stat = reader.stat_handle(77);
    assert!(stat.failure.is_none());
    let record = &stat.records[0];
    assert_eq!(
        (u64_at(record, 64), u64_at(record, 48), u64_at(record, 56)),
        (123, 8, 8192)
    );
    assert_eq!(reader.read(77, 4, 4).expect("the grown bytes"), [0x5c; 4]);
    assert_eq!(code(reader.read(77, 8, 1).err()), Some(libc::EBADF));
    reader.invalidate();
    server.join().unwrap();
}
