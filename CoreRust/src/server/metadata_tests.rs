//! A scripted operation table drives the production operation loop. No
//! channel, verbs, or filesystem dispatch is replaced inside the server engine;
//! a hook (file_hooks) fails the bulk path's file reads.
use super::*;
use crate::big_endian::{u32_at, u64_at};
use crate::{
    file_hooks::{self, Call},
    server_operations,
};
use errno::{Errno, set_errno};
use std::{ffi::c_char, mem::offset_of};

#[derive(Default)]
struct Script {
    bytes: Vec<u8>,
    cursor: usize,
    reads: Vec<usize>,
    responses: Vec<Vec<u8>>,
    bulk_calls: usize,
    write_error: c_int,
    idle_eof: bool,
}
unsafe fn script<'a>(native: *mut c_void) -> &'a mut Script {
    // SAFETY: the synchronous loop receives the uniquely borrowed test script.
    unsafe { &mut *native.cast() }
}
unsafe extern "C" fn operation_read(p: *mut c_void, out: *mut u8, count: usize, _: f64) -> c_int {
    // SAFETY: unique script and writable callback range remain live through this call.
    let script = unsafe { script(p) };
    if count == 0 {
        return 0;
    }
    script.reads.push(count);
    let Some(end) = script
        .cursor
        .checked_add(count)
        .filter(|end| *end <= script.bytes.len())
    else {
        return libc::EIO;
    };
    // SAFETY: initialized script bytes and exclusive engine output do not overlap.
    unsafe { ptr::copy_nonoverlapping(script.bytes.as_ptr().add(script.cursor), out, count) };
    script.cursor = end;
    0
}
unsafe extern "C" fn operation_write(
    p: *mut c_void,
    bytes: *const u8,
    count: usize,
    _: f64,
) -> c_int {
    // SAFETY: complete initialized response is copied during the synchronous borrow.
    unsafe {
        script(p)
            .responses
            .push(std::slice::from_raw_parts(bytes, count).to_vec())
    };
    // SAFETY: the same uniquely borrowed script remains live through this callback.
    unsafe { script(p).write_error }
}
unsafe extern "C" fn operation_wait(p: *mut c_void) -> c_int {
    // SAFETY: retained unique script.
    let script = unsafe { script(p) };
    if script.cursor < script.bytes.len() {
        0
    } else {
        libc::EIO
    }
}
unsafe extern "C" fn operation_finish(_: *mut c_void, _: f64) -> c_int {
    unreachable!("metadata responses do not terminate an authenticated session")
}
unsafe extern "C" fn operation_readable(_: *mut c_void, _: c_int) -> c_int {
    unreachable!("a bulk-TCP loop waits through wait()")
}
unsafe extern "C" fn operation_closed(_: *mut c_void) -> c_int {
    unreachable!("a bulk-TCP loop has no uplink")
}
unsafe extern "C" fn operation_stopped(p: *mut c_void) -> bool {
    // SAFETY: retained unique script distinguishes cancellation from transport EOF.
    unsafe { !script(p).idle_eof }
}
unsafe extern "C" fn operation_failure(p: *mut c_void, _: *const c_char, _: c_int, _: u64) {
    // SAFETY: retained unique script.
    unsafe { script(p).bulk_calls += 1 };
}
unsafe extern "C" fn operation_read_profile(p: *mut c_void, _: u64, _: u32) {
    // SAFETY: retained unique script.
    unsafe { script(p).bulk_calls += 1 };
}
unsafe extern "C" fn operation_status(_: *mut c_void, _: u32) -> c_int {
    0
}
unsafe extern "C" fn operation_fast_reads(_: *mut c_void) -> bool {
    unreachable!("a bulk-TCP connection takes no RDMA read")
}
static BULK_FILE_CALLS: AtomicUsize = AtomicUsize::new(0);
/// Fails each read of the file at `path` with EIO, counting it, while the
/// returned hook is installed.
fn fail_bulk_reads(path: &std::path::Path) -> file_hooks::Installed {
    use std::os::unix::fs::MetadataExt;
    let metadata = std::fs::metadata(path).unwrap();
    let file = (metadata.dev(), metadata.ino());
    file_hooks::install(move |call| match call {
        Call::Read { fd, .. } if file_hooks::identity(*fd) == Some(file) => {
            BULK_FILE_CALLS.fetch_add(1, Ordering::SeqCst);
            set_errno(Errno(libc::EIO));
            Some(-1)
        }
        _ => None,
    })
}
fn run(server: &Server, role: Role, fs: &filesystem::Session, script: &mut Script) -> c_int {
    let operations = server_operations::Io {
        read: operation_read,
        write: operation_write,
        finish: operation_finish,
        wait: operation_wait,
        readable: operation_readable,
        closed: operation_closed,
        stopped: operation_stopped,
        clock,
        read_failure: operation_failure,
        read_profile: operation_read_profile,
        injected_status: operation_status,
        fast_reads: operation_fast_reads,
    };
    let context = server_operations::Context {
        native: ptr::from_mut(script).cast(),
        io: &operations,
        read: ptr::null(),
        timeout: 10.,
        writable: true,
        bulk_tcp: true,
        auxiliary: false,
        lanes: 0,
        lane: 0,
        write_lanes: 0,
        channel: 0,
    };
    // SAFETY: every callback and resource stays live through this synchronous
    // production loop.
    unsafe { server_operations::run(&context, fs, server, role, None) }
}
fn request(operation: u64, flags: u64, handle: u64, length: u64, path: &[u8]) -> Vec<u8> {
    let mut bytes = vec![0; 72];
    for (at, value) in [
        (0, protocol::TLShareRequestMagic as u64),
        (4, protocol::TLShareProtocolVersion as u64),
        (8, operation),
        (12, flags),
        (60, path.len() as u64),
    ] {
        bytes[at..at + 4].copy_from_slice(&(value as u32).to_be_bytes());
    }
    for (at, value) in [(16, 1u64), (24, handle), (48, length)] {
        bytes[at..at + 8].copy_from_slice(&value.to_be_bytes());
    }
    bytes.extend_from_slice(path);
    bytes
}
/// A big-endian word at a record field's offset.
#[test]
fn operations_answer_with_the_generation_at_the_header_offset() {
    let server = server();
    let r = prepare(&server, false, true);
    let fs = {
        let mut state = server.lock();
        let e = state.resolve_mut(r).unwrap();
        e.connected = true;
        e.metadata = Some(Lane {
            channel: Channel(ptr::null_mut()),
            hello: metadata_hello(e, &server.share),
            worker: Worker::default(),
            stopping: false,
        });
        e.session.filesystem.clone().unwrap()
    };
    let name = format!(
        "rotorfs-metadata-generation-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    );
    // A mutation answers with the generation it produced, a stat and a
    // listing with the session's. The listing reads a directory of its own:
    // other tests add and remove entries in /private/tmp meanwhile.
    let listed = format!("{name}-listed");
    let root = std::path::Path::new("/private/tmp");
    std::fs::create_dir(root.join(&listed)).unwrap();
    let before = fs.generation();
    let mut created = 0;
    for (role, operation, path) in [
        (
            Role::Primary(r),
            protocol::TLShareOperationCreateFile as u64,
            name.as_bytes(),
        ),
        (
            Role::Metadata(r),
            protocol::TLShareOperationStat as u64,
            name.as_bytes(),
        ),
        (
            Role::Metadata(r),
            protocol::TLShareOperationList as u64,
            listed.as_bytes(),
        ),
    ] {
        let mut script = Script {
            bytes: request(operation, 0, 0, 0, path),
            ..Default::default()
        };
        assert_eq!(
            run(&server, role, &fs, &mut script),
            0,
            "opcode {operation}"
        );
        let response = &script.responses[0];
        assert_eq!(&response[8..12], &[0; 4], "opcode {operation}");
        assert_eq!(
            u64_at(
                response,
                offset_of!(protocol::TLShareResponseWire, generation)
            ),
            fs.generation(),
            "opcode {operation}"
        );
        if operation == protocol::TLShareOperationCreateFile as u64 {
            created = u64_at(response, offset_of!(protocol::TLShareResponseWire, handle));
        }
    }
    assert_ne!(fs.generation(), before);
    // The creation answers a writable handle in the session's one table,
    // which the sibling, like every lane, closes.
    assert_ne!(created, 0);
    assert!(fs.duplicate(created, true).is_ok());
    let mut script = Script {
        bytes: request(protocol::TLShareOperationClose as u64, 0, created, 0, &[]),
        ..Default::default()
    };
    assert_eq!(run(&server, Role::Metadata(r), &fs, &mut script), 0);
    assert_eq!(&script.responses[0][8..12], &[0; 4]);
    assert!(fs.duplicate(created, false).is_err());
    std::fs::remove_file(root.join(name)).unwrap();
    std::fs::remove_dir(root.join(listed)).unwrap();
}
/// The sibling polls the share's change journal: a Changes request names
/// the journal in its handle and the cursor in its generation, and its reply
/// carries the journal, the next cursor, Reset and the count at the header's
/// offsets, with the session's generation, and its entries back to back,
/// each a TLShareChangeWire, its inode, its flags and its name's length, and
/// then the name: a directory where a name appeared with no flag and no
/// name, and one where a directory went away with SUBTREE and that
/// directory's name. A Changes request with flags, a path, an offset, a
/// length or a mode is dropped before its body.
#[test]
fn metadata_sibling_polls_the_change_journal() {
    use std::os::unix::{ffi::OsStrExt, fs::MetadataExt};
    let server = server();
    let r = prepare(&server, false, true);
    let fs = {
        let mut state = server.lock();
        let e = state.resolve_mut(r).unwrap();
        e.connected = true;
        e.metadata = Some(Lane {
            channel: Channel(ptr::null_mut()),
            hello: metadata_hello(e, &server.share),
            worker: Worker::default(),
            stopping: false,
        });
        e.session.filesystem.clone().unwrap()
    };
    // The server's root is /private/tmp; the name appears in a directory of
    // the test's own.
    let directory = std::path::Path::new("/private/tmp").join(format!(
        "rotorfs-metadata-changes-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir(&directory).unwrap();
    let inode = std::fs::metadata(&directory).unwrap().ino();
    server.changes.started(server.root.as_raw_fd());
    let poll = |journal: u64, cursor: u64| {
        let mut bytes = request(protocol::TLShareOperationChanges as u64, 0, journal, 0, &[]);
        bytes[32..40].copy_from_slice(&cursor.to_be_bytes());
        let mut script = Script {
            bytes,
            ..Default::default()
        };
        assert_eq!(run(&server, Role::Metadata(r), &fs, &mut script), 0);
        script.responses
    };
    let first = poll(99, 5);
    let header = &first[0];
    assert_eq!(&header[8..12], &[0; 4]);
    assert_eq!(
        u64_at(header, offset_of!(protocol::TLShareResponseWire, handle)),
        1
    );
    assert_eq!(
        u32_at(header, offset_of!(protocol::TLShareResponseWire, mode)) as u64,
        protocol::TLShareChangesReset as u64
    );
    assert_eq!(
        u64_at(header, offset_of!(protocol::TLShareResponseWire, size)),
        0
    );
    assert_eq!(
        u32_at(
            header,
            offset_of!(protocol::TLShareResponseWire, payloadLength)
        ),
        0
    );
    assert_eq!(
        u64_at(
            header,
            offset_of!(protocol::TLShareResponseWire, generation)
        ),
        fs.generation()
    );
    assert_eq!(first.len(), 1);
    let cursor = u64_at(
        header,
        offset_of!(protocol::TLShareResponseWire, bytesTransferred),
    );
    let created = directory.join("new");
    server.changes.note(
        server.root.as_raw_fd(),
        &[(created.as_os_str().as_bytes(), 0x100)],
        server.clock(),
    );
    let changed = poll(1, cursor);
    let header = &changed[0];
    assert_eq!(&header[8..12], &[0; 4]);
    assert_eq!(
        u64_at(header, offset_of!(protocol::TLShareResponseWire, handle)),
        1
    );
    assert_eq!(
        u64_at(
            header,
            offset_of!(protocol::TLShareResponseWire, bytesTransferred)
        ),
        cursor + 1
    );
    assert_eq!(
        u32_at(header, offset_of!(protocol::TLShareResponseWire, mode)),
        0
    );
    assert_eq!(
        u64_at(header, offset_of!(protocol::TLShareResponseWire, size)),
        1
    );
    assert_eq!(
        u32_at(
            header,
            offset_of!(protocol::TLShareResponseWire, payloadLength)
        ),
        16
    );
    assert_eq!(
        u64_at(
            header,
            offset_of!(protocol::TLShareResponseWire, generation)
        ),
        fs.generation()
    );
    let entry = |inode: u64, flags: u32, name: &[u8]| {
        let mut wire = [0; size_of::<protocol::TLShareChangeWire>()];
        wire[offset_of!(protocol::TLShareChangeWire, inode)..][..8]
            .copy_from_slice(&inode.to_be_bytes());
        wire[offset_of!(protocol::TLShareChangeWire, flags)..][..4]
            .copy_from_slice(&flags.to_be_bytes());
        wire[offset_of!(protocol::TLShareChangeWire, nameLength)..][..4]
            .copy_from_slice(&(name.len() as u32).to_be_bytes());
        [&wire[..], name].concat()
    };
    assert_eq!(changed[1], entry(inode, 0, b""));
    // A directory removed in it journals the directory with that name, as a
    // subtree, and then plainly again.
    server.changes.note(
        server.root.as_raw_fd(),
        &[(directory.join("gone").as_os_str().as_bytes(), 0x2_0200)],
        server.clock(),
    );
    let subtree = poll(1, cursor + 1);
    assert_eq!(
        u64_at(&subtree[0], offset_of!(protocol::TLShareResponseWire, size)),
        2
    );
    assert_eq!(
        u32_at(
            &subtree[0],
            offset_of!(protocol::TLShareResponseWire, payloadLength)
        ),
        16 + 4 + 16
    );
    assert_eq!(
        subtree[1],
        [
            entry(inode, protocol::TLShareChangeSubtree as u32, b"gone"),
            entry(inode, 0, b"")
        ]
        .concat()
    );
    for field in 0..5 {
        let mut bytes = request(
            protocol::TLShareOperationChanges as u64,
            if field == 0 { 1 } else { 0 },
            1,
            0,
            if field == 1 { b"x" } else { &[] },
        );
        bytes[32..40].copy_from_slice(&cursor.to_be_bytes());
        match field {
            2 => bytes[40..48].copy_from_slice(&1u64.to_be_bytes()),
            3 => bytes[48..56].copy_from_slice(&1u64.to_be_bytes()),
            4 => bytes[56..60].copy_from_slice(&1u32.to_be_bytes()),
            _ => {}
        }
        bytes.extend_from_slice(&[0xff; 25]);
        let mut script = Script {
            bytes,
            ..Default::default()
        };
        assert_eq!(
            run(&server, Role::Metadata(r), &fs, &mut script),
            -1,
            "field {field}"
        );
        assert_eq!(script.cursor, 72, "field {field} consumed its body");
        assert!(script.responses.is_empty());
    }
    std::fs::remove_dir(directory).unwrap();
}
#[test]
fn metadata_operation_loop_rejects_bulk_before_body_and_shares_open_stat_close() {
    let server = server();
    let r = prepare(&server, true, true);
    let fs = {
        let mut state = server.lock();
        let e = state.resolve_mut(r).unwrap();
        e.connected = true;
        e.metadata = Some(Lane {
            channel: Channel(ptr::null_mut()),
            hello: metadata_hello(e, &server.share),
            worker: Worker::default(),
            stopping: false,
        });
        e.session.filesystem.clone().unwrap()
    };
    let name = format!(
        "rotorfs-metadata-engine-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    );
    let path = std::path::Path::new("/private/tmp").join(&name);
    std::fs::write(&path, b"content").unwrap();
    let mut script = Script {
        bytes: request(
            protocol::TLShareOperationOpen as u64,
            protocol::TLShareRequestFlagOpenRead as u64,
            0,
            0,
            name.as_bytes(),
        ),
        ..Default::default()
    };
    assert_eq!(run(&server, Role::Metadata(r), &fs, &mut script), 0);
    assert_eq!(script.responses.len(), 1);
    assert_eq!(&script.responses[0][8..12], &[0; 4]);
    let handle = u64_at(
        &script.responses[0],
        offset_of!(protocol::TLShareResponseWire, handle),
    );
    assert_ne!(handle, 0);
    assert!(
        server
            .read_batch_descriptors(Role::Primary(r), &[handle])
            .is_ok()
    );
    let mut script = Script {
        bytes: request(protocol::TLShareOperationStat as u64, 0, handle, 0, &[]),
        ..Default::default()
    };
    assert_eq!(run(&server, Role::Metadata(r), &fs, &mut script), 0);
    assert_eq!(&script.responses[0][8..12], &[0; 4]);
    assert_eq!(
        u64::from_be_bytes(script.responses[0][48..56].try_into().unwrap()),
        7
    );
    // An admitted ordinary primary Read still reaches the existing TCP engine.
    // The hook fails its pread, proving this is the bulk path.
    let hook = fail_bulk_reads(&path);
    BULK_FILE_CALLS.store(0, Ordering::SeqCst);
    let mut script = Script {
        bytes: request(protocol::TLShareOperationRead as u64, 0, handle, 1, &[]),
        ..Default::default()
    };
    assert_eq!(run(&server, Role::Primary(r), &fs, &mut script), -1);
    assert_eq!(script.responses.len(), 1);
    assert_eq!(&script.responses[0][8..12], &[0; 4]);
    assert_eq!(BULK_FILE_CALLS.load(Ordering::SeqCst), 1);
    BULK_FILE_CALLS.store(0, Ordering::SeqCst);
    for operation in [
        protocol::TLShareOperationRead as u64,
        protocol::TLShareOperationWrite as u64,
        protocol::TLShareOperationReadBatch as u64,
        protocol::TLShareOperationCreateFile as u64,
        protocol::TLShareOperationCreateDirectory as u64,
        protocol::TLShareOperationRemove as u64,
        protocol::TLShareOperationRename as u64,
        protocol::TLShareOperationTruncate as u64,
        protocol::TLShareOperationCreateSymlink as u64,
        protocol::TLShareOperationOpen as u64,
        protocol::TLShareOperationSynchronize as u64,
    ] {
        let batch = operation == protocol::TLShareOperationReadBatch as u64;
        let open = operation == protocol::TLShareOperationOpen as u64;
        let sync = operation == protocol::TLShareOperationSynchronize as u64;
        let flags = if open {
            protocol::TLShareRequestFlagOpenRead | protocol::TLShareRequestFlagOpenWrite
        } else {
            0
        };
        let h = if batch || open || sync { 0 } else { handle };
        let length = if batch
            || operation == protocol::TLShareOperationRead as u64
            || operation == protocol::TLShareOperationWrite as u64
        {
            1
        } else {
            0
        };
        let mut bytes = request(
            operation,
            flags as u64,
            h,
            length,
            if open { name.as_bytes() } else { &[] },
        );
        bytes.extend_from_slice(&[0xff; 25]); // Poisoned body must remain unread, including batch entries/Ready.
        let mut script = Script {
            bytes,
            ..Default::default()
        };
        assert_eq!(
            run(&server, Role::Metadata(r), &fs, &mut script),
            -1,
            "opcode {operation}"
        );
        assert_eq!(script.cursor, 72, "opcode {operation} consumed its body");
        assert_eq!(script.reads, [72]);
        assert!(script.responses.is_empty());
        assert_eq!(script.bulk_calls, 0);
    }
    assert_eq!(BULK_FILE_CALLS.load(Ordering::SeqCst), 0);
    server.lock().resolve_mut(r).unwrap().active = false;
    let mut bytes = request(protocol::TLShareOperationRead as u64, 0, handle, 1, &[]);
    bytes.extend_from_slice(&[0xff; 25]);
    let mut script = Script {
        bytes,
        ..Default::default()
    };
    assert_eq!(run(&server, Role::Primary(r), &fs, &mut script), -1);
    assert_eq!(script.cursor, 72);
    assert_eq!(script.reads, [72]);
    assert!(script.responses.is_empty());
    assert_eq!(script.bulk_calls, 0);
    assert_eq!(BULK_FILE_CALLS.load(Ordering::SeqCst), 0);
    drop(hook);
    server.lock().resolve_mut(r).unwrap().active = true;
    let mut script = Script {
        bytes: request(protocol::TLShareOperationClose as u64, 0, handle, 0, &[]),
        ..Default::default()
    };
    assert_eq!(run(&server, Role::Metadata(r), &fs, &mut script), 0);
    assert_eq!(&script.responses[0][8..12], &[0; 4]);
    assert!(matches!(fs.duplicate(handle, false), Err(error) if error == libc::EBADF));
    assert_eq!(std::fs::read(&path).unwrap(), b"content");
    std::fs::remove_file(path).unwrap();
}

#[test]
fn metadata_transport_loss_preserves_resume_but_malformed_and_ambiguous_operations_do_not() {
    for failure in ["idle", "stat", "malformed", "open", "close"] {
        let server = server();
        let r = prepare(&server, false, true);
        let mut channels: Vec<_> = (1..=2)
            .map(|id| {
                Box::new(TestChannel {
                    owner: Arc::as_ptr(&server),
                    id,
                })
            })
            .collect();
        let (fs, mut resume) = {
            let mut state = server.lock();
            let e = state.resolve_mut(r).unwrap();
            e.connected = true;
            e.channel = Some(Channel(ptr::from_mut(&mut *channels[0]).cast()));
            e.metadata = Some(Lane {
                channel: Channel(ptr::from_mut(&mut *channels[1]).cast()),
                hello: metadata_hello(e, &server.share),
                worker: Worker {
                    thread: Some(Thread(2usize as *mut c_void)),
                    running: true,
                    joining: false,
                },
                stopping: false,
            });
            (
                e.session.filesystem.clone().unwrap(),
                metadata_hello(e, &server.share),
            )
        };
        resume.0[8..12].copy_from_slice(
            &((protocol::TLShareFlagResume
                | protocol::TLShareFlagBulkTCP
                | protocol::TLShareFlagReadWrite) as u32)
                .to_be_bytes(),
        );
        let name = format!("rotorfs-metadata-eof-{}-{failure}", std::process::id());
        let path = std::path::Path::new("/private/tmp").join(&name);
        std::fs::write(&path, b"content").unwrap();
        let mut script = Script {
            idle_eof: true,
            ..Default::default()
        };
        match failure {
            "idle" => (), // wait returns EOF without the native cancellation flag.
            "malformed" => script.bytes = vec![0; 72],
            "stat" => {
                script.bytes = request(
                    protocol::TLShareOperationStat as u64,
                    0,
                    0,
                    0,
                    name.as_bytes(),
                );
                script.write_error = libc::EIO;
            }
            "open" => {
                script.bytes = request(
                    protocol::TLShareOperationOpen as u64,
                    protocol::TLShareRequestFlagOpenRead as u64,
                    0,
                    0,
                    name.as_bytes(),
                );
                script.write_error = libc::EIO;
            }
            "close" => {
                let (handle, _) = fs
                    .open_handle(name.as_bytes(), protocol::TLShareRequestFlagOpenRead as u32)
                    .unwrap();
                script.bytes = request(protocol::TLShareOperationClose as u64, 0, handle, 0, &[]);
                script.write_error = libc::EIO;
            }
            _ => unreachable!(),
        }
        let resumable = matches!(failure, "idle" | "stat");
        assert_eq!(run(&server, Role::Metadata(r), &fs, &mut script), -1);
        // The sibling observes loss first, before primary stop_lanes marks it.
        server.finish_connection(Role::Metadata(r));
        assert!(!server.admitted(Role::Primary(r)));
        assert!(!server.read_batch_admitted(Role::Primary(r)));
        assert!(!server.admitted(Role::Metadata(r)));
        crate::server::connection::disconnected(&server, Role::Primary(r));
        server.finish_connection(Role::Primary(r));
        {
            let mut state = server.lock();
            let e = state.resolve_mut(r).unwrap();
            assert!(e.metadata.is_none() && !e.worker.running);
            assert_eq!(e.session.resumable, resumable);
            assert_eq!(e.session.filesystem.is_some(), resumable);
            if resumable {
                assert_eq!(e.session.epoch, r.generation);
                assert_eq!(
                    e.session.deadline,
                    100. + crate::server::TLShareResumeGraceSeconds as f64
                );
                assert_eq!(e.session.identifier, [3; 16]);
                assert_eq!(e.session.secret, [4; 32]);
            } else {
                assert_eq!(e.session.epoch, 0);
            }
            // Model start_primary publication; use the original credentials.
            e.active = true;
            e.worker.running = true;
        }
        let channel = Channel(ptr::from_mut(&mut *channels[0]).cast());
        crate::server::connection::run(&server, Role::Primary(r), channel, resume);
        let written = effects(&server).written.lock().unwrap();
        let config = written.last().unwrap();
        let status = u32::from_be_bytes(config[8..12].try_into().unwrap());
        assert_eq!(
            status,
            if resumable { 0 } else { libc::EACCES as u32 },
            "{failure}"
        );
        if resumable {
            assert_eq!(&config[156..172], &[3; 16]);
            assert_eq!(&config[172..204], &[4; 32]);
        }
        std::fs::remove_file(path).unwrap();
    }
}

/// The filesystem session of a connection whose metadata sibling is up, as
/// a connection that bound one serves it.
fn metadata_session(server: &Server, r: Reference) -> Arc<filesystem::Session> {
    let mut state = server.lock();
    let e = state.resolve_mut(r).unwrap();
    e.connected = true;
    e.metadata = Some(Lane {
        channel: Channel(ptr::null_mut()),
        hello: metadata_hello(e, &server.share),
        worker: Worker::default(),
        stopping: false,
    });
    e.session.filesystem.clone().unwrap()
}
/// The replies a script's requests received: each response header and the
/// payload that followed it, if any.
fn replies(script: &Script) -> Vec<(&[u8], &[u8])> {
    let header = size_of::<protocol::TLShareResponseWire>();
    let mut replies = Vec::new();
    let mut writes = script.responses.iter().peekable();
    while let Some(response) = writes.next() {
        assert_eq!(response.len(), header);
        let length = u32_at(
            response,
            offset_of!(protocol::TLShareResponseWire, payloadLength),
        );
        let status = u32_at(response, offset_of!(protocol::TLShareResponseWire, status));
        let payload = if status == 0 && length > 0 {
            writes.next().unwrap().as_slice()
        } else {
            &[]
        };
        assert_eq!(payload.len(), if status == 0 { length as usize } else { 0 });
        replies.push((response.as_slice(), payload));
    }
    replies
}
/// A Lookup answers the item a name finds and the spelling its directory
/// holds the item under: a name in another case, where the volume ignores
/// case, or in another Unicode normalization form finds the item, and the
/// reply's payload, sized at the header's offset, spells it as the
/// directory does, as a hard link in another directory spells it there. The
/// root has no spelling, and a name the volume does not hold is ENOENT.
#[test]
fn lookup_answers_the_spelling_the_directory_holds() {
    use std::os::unix::fs::MetadataExt;
    let server = server();
    let r = prepare(&server, false, true);
    let fs = metadata_session(&server, r);
    let base = format!("rotorfs-lookup-spelling-{}", std::process::id());
    let directory = std::path::Path::new("/private/tmp").join(&base);
    // A run that was killed leaves its directory, and a later process may
    // have its ID: such a directory goes before the test makes its own.
    let _ = std::fs::remove_dir_all(&directory);
    std::fs::create_dir_all(directory.join("Other")).unwrap();
    std::fs::write(directory.join("Mixed.TXT"), b"x").unwrap();
    std::fs::write(directory.join("cafe\u{301}"), []).unwrap();
    std::fs::hard_link(directory.join("Mixed.TXT"), directory.join("Other/LINK")).unwrap();
    let cases = [
        ("Mixed.TXT", "Mixed.TXT"),
        ("mixed.txt", "Mixed.TXT"),
        ("caf\u{e9}", "cafe\u{301}"),
        ("CAF\u{c9}", "cafe\u{301}"),
        ("other", "Other"),
        ("Other/link", "LINK"),
        ("absent", ""),
    ];
    let mut bytes = request(protocol::TLShareOperationLookup as u64, 0, 0, 0, &[]);
    for (name, _) in cases {
        let path = format!("{base}/{name}");
        bytes.extend(request(
            protocol::TLShareOperationLookup as u64,
            0,
            0,
            0,
            path.as_bytes(),
        ));
    }
    let mut script = Script {
        bytes,
        ..Default::default()
    };
    assert_eq!(run(&server, Role::Metadata(r), &fs, &mut script), 0);
    let replies = replies(&script);
    assert_eq!(replies.len(), cases.len() + 1);
    let (root, spelling) = replies[0];
    assert_eq!(
        u32_at(root, offset_of!(protocol::TLShareResponseWire, status)),
        0
    );
    assert!(spelling.is_empty());
    for ((name, stored), (response, spelling)) in cases.into_iter().zip(&replies[1..]) {
        let status = u32_at(response, offset_of!(protocol::TLShareResponseWire, status));
        match std::fs::symlink_metadata(directory.join(name)) {
            Ok(metadata) => {
                assert_eq!(status, 0, "{name}");
                assert_eq!(*spelling, stored.as_bytes(), "{name}");
                assert_eq!(
                    u64_at(response, offset_of!(protocol::TLShareResponseWire, itemID)),
                    metadata.ino(),
                    "{name}"
                );
                let parent = directory.join(name).parent().unwrap().metadata().unwrap();
                assert_eq!(
                    u64_at(
                        response,
                        offset_of!(protocol::TLShareResponseWire, parentID)
                    ),
                    parent.ino(),
                    "{name}"
                );
            }
            Err(error) => assert_eq!(Some(status as c_int), error.raw_os_error(), "{name}"),
        }
    }
    assert_eq!(
        u32_at(
            replies.last().unwrap().0,
            offset_of!(protocol::TLShareResponseWire, status)
        ),
        libc::ENOENT as u32
    );
    std::fs::remove_dir_all(directory).unwrap();
}
/// The time this thread has run, in seconds.
fn thread_cpu() -> f64 {
    let mut now = libc::timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: a writable timespec for the duration of the call.
    let status = unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &mut now) };
    assert_eq!(status, 0);
    now.tv_sec as f64 + now.tv_nsec as f64 / 1e9
}
/// What a Lookup and a Stat of one name cost the server in a directory of
/// 100, 2,000 and 5,000 empty files, through the production operation loop:
/// each request names a file as the directory spells it, or in upper case,
/// and the loop runs on this thread, so the thread's CPU time is the
/// server's. One warm pass, then the measured one. A measurement, not a
/// check, run by hand:
/// `cargo test --release --lib -- --ignored --nocapture lookup_cost`.
#[test]
#[ignore = "a measurement, not a check"]
fn lookup_cost() {
    const REQUESTS: usize = 1000;
    let server = server();
    let r = prepare(&server, false, true);
    let fs = metadata_session(&server, r);
    let base = format!("rotorfs-lookup-cost-{}", std::process::id());
    let root = std::path::Path::new("/private/tmp").join(&base);
    // A run that was stopped leaves its directory, and a later process may
    // have its ID: such a directory goes before the run makes its own.
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir(&root).unwrap();
    for entries in [100, 2000, 5000] {
        let directory = root.join(entries.to_string());
        std::fs::create_dir(&directory).unwrap();
        for i in 0..entries {
            std::fs::File::create(directory.join(format!("f{i:05}"))).unwrap();
        }
        for (label, operation, prefix) in [
            ("Lookup", protocol::TLShareOperationLookup, "f"),
            (
                "Lookup in upper case",
                protocol::TLShareOperationLookup,
                "F",
            ),
            ("Stat", protocol::TLShareOperationStat, "f"),
        ] {
            let mut bytes = Vec::new();
            for i in 0..REQUESTS {
                let path = format!("{base}/{entries}/{prefix}{:05}", i % entries);
                bytes.extend(request(operation as u64, 0, 0, 0, path.as_bytes()));
            }
            let mut cost = (0., 0.);
            for _ in 0..2 {
                let mut script = Script {
                    bytes: bytes.clone(),
                    ..Default::default()
                };
                let (wall, cpu) = (std::time::Instant::now(), thread_cpu());
                assert_eq!(run(&server, Role::Metadata(r), &fs, &mut script), 0);
                cost = (wall.elapsed().as_secs_f64(), thread_cpu() - cpu);
                let replies = replies(&script);
                assert_eq!(replies.len(), REQUESTS);
                assert!(replies.iter().all(|(response, _)| {
                    u32_at(response, offset_of!(protocol::TLShareResponseWire, status)) == 0
                }));
            }
            eprintln!(
                "{entries:>5} entries, {label}: {:.1} us wall, {:.1} us server CPU per request",
                cost.0 / REQUESTS as f64 * 1e6,
                cost.1 / REQUESTS as f64 * 1e6
            );
        }
    }
    std::fs::remove_dir_all(root).unwrap();
}
