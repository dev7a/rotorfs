use super::*;
use crate::server::platform::Transport;
use std::mem::offset_of;
use std::os::fd::AsRawFd;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicPtr, AtomicUsize, Ordering};
type Gate = Arc<(Mutex<(bool, bool)>, Condvar)>;
struct Effects {
    owner: AtomicPtr<Server>,
    join_error: AtomicI32,
    deny_on_cancel: AtomicBool,
    write_error: AtomicI32,
    calls: Mutex<Vec<(&'static str, usize)>>,
    ready: Mutex<Vec<bool>>,
    written: Mutex<Vec<Vec<u8>>>,
    join_gate: Mutex<Option<Gate>>,
    metadata_finish_on_join: Mutex<Option<(Reference, usize)>>,
    released: Arc<AtomicUsize>,
}
fn effects(server: &Server) -> &Effects {
    // SAFETY: test server owns Effects through its copied release callback.
    unsafe { &*server.native.cast() }
}
unsafe fn native<'a>(p: *mut c_void) -> &'a Effects {
    // SAFETY: each callback receives the retained fixture context.
    unsafe { &*p.cast() }
}
unsafe extern "C" fn launch(
    _: *mut c_void,
    _: unsafe extern "C" fn(*mut c_void) -> *mut c_void,
    _: *mut c_void,
    error: *mut c_int,
) -> *mut c_void {
    // SAFETY: native launch error output is exclusively borrowed.
    unsafe { *error = libc::EAGAIN };
    ptr::null_mut()
}
unsafe extern "C" fn join(p: *mut c_void, t: *mut c_void) -> c_int {
    // SAFETY: fixture context retained for the whole join effect.
    let n = unsafe { native(p) };
    // SAFETY: test owner remains retained until all test operations have returned.
    let server = unsafe { &*n.owner.load(Ordering::SeqCst) };
    assert!(
        server.state.try_lock().is_ok(),
        "join must run outside registry lock"
    );
    n.calls.lock().unwrap().push(("join", t as usize));
    let finish = *n.metadata_finish_on_join.lock().unwrap();
    if let Some((reference, token)) = finish
        && token == t as usize
    {
        *n.metadata_finish_on_join.lock().unwrap() = None;
        server.finish_connection(Role::Metadata(reference));
    }
    let gate = n.join_gate.lock().unwrap().clone();
    if let Some(gate) = gate {
        let (mut flags, changed) = (gate.0.lock().unwrap(), &gate.1);
        flags.0 = true;
        changed.notify_all();
        while !flags.1 {
            flags = changed.wait(flags).unwrap();
        }
    }
    n.join_error.load(Ordering::SeqCst)
}
// Fixture channel records are owned by the test. Capture and cancel identify
// the exact channel, as native retained TLS/dup-fd handles do in production.
struct TestChannel {
    owner: *const Server,
    id: usize,
}
unsafe extern "C" fn capture(channel: *mut c_void, error: *mut c_int) -> *mut c_void {
    // SAFETY: fixture retains this record across every cancellation/close callback.
    let ch = unsafe { &*channel.cast::<TestChannel>() };
    // SAFETY: same retained owner and exclusive error output.
    let server = unsafe {
        *error = 0;
        &*ch.owner
    };
    effects(server)
        .calls
        .lock()
        .unwrap()
        .push(("capture", ch.id));
    channel
}
unsafe extern "C" fn cancel(channel: *mut c_void) {
    // SAFETY: independently retained fixture channel survives until test cleanup.
    let ch = unsafe { &*channel.cast::<TestChannel>() };
    // SAFETY: owner retained through cancellation.
    let server = unsafe { &*ch.owner };
    assert!(
        server.state.try_lock().is_ok(),
        "cancel must run outside registry lock"
    );
    if effects(server).deny_on_cancel.load(Ordering::SeqCst) {
        let references = {
            let state = server.lock();
            state
                .entries
                .iter()
                .enumerate()
                .filter_map(|(index, entry)| {
                    entry.as_ref().map(|entry| {
                        assert_eq!(
                            entry.session.epoch, 0,
                            "authority must be invalidated before cancellation callback reentry"
                        );
                        Reference {
                            index,
                            generation: entry.generation,
                        }
                    })
                })
                .collect::<Vec<_>>()
        };
        for reference in references {
            assert!(!server.admitted(Role::Primary(reference)));
            assert!(!server.read_batch_admitted(Role::Primary(reference)));
            assert!(!server.admitted(Role::Metadata(reference)));
            for lane in 0..protocol::TLShareMaximumReadLanes as usize - 1 {
                assert!(!server.admitted(Role::Lane(reference, lane)));
            }
        }
    }
    effects(server)
        .calls
        .lock()
        .unwrap()
        .push(("cancel", ch.id));
}
unsafe extern "C" fn close(channel: *mut c_void) {
    // SAFETY: fixture retains the channel token; close only records native release.
    let ch = unsafe { &*channel.cast::<TestChannel>() };
    // SAFETY: owner retained through this final effect.
    effects(unsafe { &*ch.owner })
        .calls
        .lock()
        .unwrap()
        .push(("close", ch.id));
}
unsafe extern "C" fn read(_: *mut c_void, _: *mut u8, _: usize, _: f64) -> c_int {
    libc::EIO
}
unsafe extern "C" fn write(channel: *mut c_void, bytes: *const u8, length: usize, _: f64) -> c_int {
    // SAFETY: fixture token and owner are retained through synchronous writes.
    let ch = unsafe { &*channel.cast::<TestChannel>() };
    // SAFETY: same owner lifetime.
    let server = unsafe { &*ch.owner };
    let n = effects(server);
    let state = server
        .state
        .try_lock()
        .expect("write must run outside registry lock");
    n.ready
        .lock()
        .unwrap()
        .push(state.entries.iter().flatten().any(|e| e.connected));
    // SAFETY: complete initialized proof/config record borrowed for synchronous write.
    n.written
        .lock()
        .unwrap()
        .push(unsafe { std::slice::from_raw_parts(bytes, length) }.to_vec());
    n.write_error.load(Ordering::SeqCst)
}
unsafe extern "C" fn check(_: *mut c_void) -> c_int {
    0
}
unsafe extern "C" fn finish(channel: *mut c_void, deadline: f64) -> c_int {
    // SAFETY: the test owns its channel and server across this synchronous effect.
    let ch = unsafe { &*channel.cast::<TestChannel>() };
    // SAFETY: same retained test owner.
    let server = unsafe { &*ch.owner };
    assert!(
        server.state.try_lock().is_ok(),
        "finish must not hold the registry lock"
    );
    assert!(deadline > 100. && deadline <= 110.);
    effects(server)
        .calls
        .lock()
        .unwrap()
        .push(("finish", ch.id));
    0
}
unsafe extern "C" fn clock() -> f64 {
    100.
}
unsafe extern "C" fn random(out: *mut u8, length: usize) {
    // SAFETY: system-RNG substitute fills the exclusive requested output range.
    unsafe { ptr::write_bytes(out, 1, length) };
}
unsafe extern "C" fn routes(_: *mut c_void, _: *mut u8) -> c_int {
    libc::ENODEV
}
unsafe extern "C" fn transport(_: *mut c_void, _: *mut c_void, _: u32, _: *mut Transport) -> c_int {
    libc::EIO
}
unsafe extern "C" fn free_transport(_: *mut c_void) {}
/// A connection's projection for a lane over made-up verbs (ibv::fake): its
/// channel `native` and operation table, and no stop flag. LaneContexts::new
/// builds the lane's contexts from it, as a connection does.
fn projection(native: *mut c_void, operations: &'static crate::server_operations::Io) -> Transport {
    Transport {
        native,
        stop: ptr::null(),
        operations,
    }
}
unsafe extern "C" fn event(
    p: *mut c_void,
    _: *mut c_void,
    connected: bool,
    _: *const [u8; 16],
    _: *const [u8; 16],
    _: *const [u8; 64],
    _: bool,
    _: bool,
    _: *const crate::telemetry::Page,
) {
    // SAFETY: retained native event sink.
    let n = unsafe { native(p) };
    n.calls.lock().unwrap().push((
        if connected {
            "connected"
        } else {
            "disconnected"
        },
        0,
    ));
}
unsafe extern "C" fn result(
    _: *mut c_void,
    _: *const u8,
    _: *const std::ffi::c_char,
    _: bool,
    _: bool,
    _: bool,
) {
}
unsafe extern "C" fn release(p: *mut c_void) {
    // SAFETY: final release consumes the one fixture allocation after all borrowers.
    let n = unsafe { Box::from_raw(p.cast::<Effects>()) };
    n.released.fetch_add(1, Ordering::SeqCst);
}
fn server() -> Arc<Server> {
    server_with_page(None)
}
/// A server that counts its sessions' reads and writes on `page`.
fn server_with_page(page: Option<crate::telemetry::Writer>) -> Arc<Server> {
    let native = Box::into_raw(Box::new(Effects {
        owner: AtomicPtr::new(ptr::null_mut()),
        join_error: AtomicI32::new(0),
        deny_on_cancel: AtomicBool::new(false),
        write_error: AtomicI32::new(0),
        calls: Mutex::new(Vec::new()),
        ready: Mutex::new(Vec::new()),
        written: Mutex::new(Vec::new()),
        join_gate: Mutex::new(None),
        metadata_finish_on_join: Mutex::new(None),
        released: Arc::new(AtomicUsize::new(0)),
    }));
    let server = Arc::new(Server {
        native: native.cast(),
        io: Io {
            launch,
            join,
            capture,
            cancel,
            close,
            read,
            write,
            finish,
            check,
            clock,
            random,
            routes,
            transport,
            drop_transport: free_transport,
            session_event: event,
            control_result: result,
            release,
        },
        root: std::fs::File::open("/private/tmp").unwrap().into(),
        share: [1; 16],
        name: b"Owner".to_vec(),
        writable: true,
        telemetry: page,
        changes: crate::server::changes::Changes::new(1),
        state: Mutex::new(State::new()),
        changed: Condvar::new(),
    });
    effects(&server)
        .owner
        .store(Arc::as_ptr(&server).cast_mut(), Ordering::SeqCst);
    server
}
fn identity() -> Identity {
    Identity {
        trust: [2; 16],
        fingerprint: [b'a'; 64],
    }
}
fn prepare(server: &Server, striped: bool, writable: bool) -> Reference {
    let mut s = server.lock();
    let r = s.authorize(identity(), [0; 64]).unwrap();
    let e = s.resolve_mut(r).unwrap();
    e.active = true;
    e.worker.running = true;
    e.hello.0[32..48].copy_from_slice(&identity().trust);
    let flags = if striped {
        protocol::TLShareFlagStripedRead
    } else {
        0
    } | if writable {
        protocol::TLShareFlagReadWrite
    } else {
        0
    };
    e.hello.0[8..12].copy_from_slice(&(flags as u32).to_be_bytes());
    if striped {
        e.hello.0[12..16].copy_from_slice(&(2u32 << 16).to_be_bytes());
    }
    e.hello.0[96] = 1;
    e.hello.0[112] = 2;
    e.session.filesystem = Some(Arc::new(
        filesystem::Session::new(server.root.as_raw_fd(), writable, 1).unwrap(),
    ));
    e.session.writable = writable;
    e.session.resumable = !striped;
    e.session.epoch = r.generation;
    e.session.identifier = [3; 16];
    e.session.secret = [4; 32];
    e.session.identity = identity();
    r
}
fn lane_hello(e: &Entry) -> Hello {
    let mut h = e.hello.clone();
    h.0[12..16].copy_from_slice(&((2u32 << 16) | 1).to_be_bytes());
    h.0[48..64].copy_from_slice(&e.session.identifier);
    h.0[64..96].copy_from_slice(&e.session.secret);
    h.0[96] = 3;
    h.0[112] = 4;
    h
}
#[test]
fn lane_authority_binds_epoch_flags_credentials_and_live_parent() {
    for writable in [false, true] {
        let server = server();
        let r = prepare(&server, true, writable);
        let mut s = server.lock();
        let e = s.resolve_mut(r).unwrap();
        e.connected = true;
        let hello = lane_hello(e);
        e.lanes[0] = Some(Lane {
            channel: Channel(ptr::null_mut()),
            hello,
            worker: Worker::default(),
            stopping: false,
        });
        assert!(Server::lane_authorized(e, r, 0));
        for at in [8, 32, 48, 64] {
            e.lanes[0].as_mut().unwrap().hello.0[at] ^= 1;
            assert!(!Server::lane_authorized(e, r, 0));
            e.lanes[0].as_mut().unwrap().hello.0[at] ^= 1;
        }
        e.authorized = false;
        assert!(!Server::lane_authorized(e, r, 0));
        e.authorized = true;
        e.active = false;
        assert!(!Server::lane_authorized(e, r, 0));
        e.active = true;
        e.connected = false;
        assert!(!Server::lane_authorized(e, r, 0));
        e.connected = true;
        e.session.epoch += 1;
        assert!(!Server::lane_authorized(e, r, 0));
        e.session.epoch -= 1;
        e.generation += 1;
        assert!(!Server::lane_authorized(e, r, 0));
        e.generation -= 1;
        e.session.writable = !writable;
        assert!(!Server::lane_authorized(e, r, 0));
        e.session.writable = writable;
        e.lanes[0].as_mut().unwrap().stopping = true;
        assert!(!Server::lane_authorized(e, r, 0));
    }
}
#[test]
fn joins_claim_exact_token_outside_registry_and_never_clear_replacement() {
    let server = server();
    let r = prepare(&server, false, true);
    let first = Thread(ptr::dangling_mut());
    let second = Thread(2usize as *mut c_void);
    {
        let mut s = server.lock();
        let e = s.resolve_mut(r).unwrap();
        e.worker.running = false;
        e.worker.thread = Some(first);
        e.worker.joining = true;
    }
    let gate = Arc::new((Mutex::new((false, false)), Condvar::new()));
    *effects(&server).join_gate.lock().unwrap() = Some(gate.clone());
    let worker = {
        let server = server.clone();
        std::thread::spawn(move || server.join_claimed(r, Thread(ptr::dangling_mut())))
    };
    {
        let mut flags = gate.0.lock().unwrap();
        while !flags.0 {
            flags = gate.1.wait(flags).unwrap();
        }
    }
    {
        let mut s = server.lock();
        let e = s.resolve_mut(r).unwrap();
        e.generation += 1;
        e.worker.thread = Some(second);
        e.worker.joining = true;
    }
    {
        let mut flags = gate.0.lock().unwrap();
        flags.1 = true;
        gate.1.notify_all();
    }
    assert_eq!(worker.join().unwrap(), Err(libc::ESTALE));
    let s = server.lock();
    let e = s.entries[r.index].as_ref().unwrap();
    assert_eq!(e.worker.thread, Some(second));
    assert!(e.worker.joining);
}
#[test]
fn failed_join_retains_token_and_fences_reauthorization() {
    let server = server();
    let r = prepare(&server, false, true);
    {
        let mut s = server.lock();
        let e = s.resolve_mut(r).unwrap();
        e.worker.running = false;
        e.worker.thread = Some(Thread(ptr::dangling_mut()));
    }
    effects(&server)
        .join_error
        .store(libc::EDEADLK, Ordering::SeqCst);
    assert_eq!(server.join_reference(r, None), Err(libc::EDEADLK));
    {
        let mut s = server.lock();
        let e = s.resolve_mut(r).unwrap();
        assert!(e.worker.thread.is_some() && !e.worker.joining);
        e.authorized = false;
        assert_eq!(s.authorize(identity(), [0; 64]), Err(libc::EBUSY));
    }
    effects(&server).join_error.store(0, Ordering::SeqCst);
    assert!(server.join_reference(r, None).is_ok());
}
#[test]
fn parent_cancels_every_lane_before_any_join_and_fences_failed_retirement() {
    let server = server();
    let r = prepare(&server, true, true);
    let mut channels: Vec<Box<TestChannel>> = (1..=3)
        .map(|id| {
            Box::new(TestChannel {
                owner: Arc::as_ptr(&server),
                id,
            })
        })
        .collect();
    {
        let mut s = server.lock();
        let e = s.resolve_mut(r).unwrap();
        e.connected = true;
        for (index, ch) in channels.iter_mut().enumerate() {
            let hello = lane_hello(e);
            e.lanes[index] = Some(Lane {
                channel: Channel(ptr::from_mut(&mut **ch).cast()),
                hello,
                worker: Worker {
                    thread: Some(Thread((index + 1) as *mut c_void)),
                    running: true,
                    joining: false,
                },
                stopping: false,
            });
        }
    }
    effects(&server)
        .join_error
        .store(libc::EDEADLK, Ordering::SeqCst);
    server.finish_connection(Role::Primary(r));
    {
        let s = server.lock();
        let e = s.resolve(r).unwrap();
        assert_eq!(e.fence, Some(libc::EDEADLK));
        assert!(!e.worker.running);
        assert!(e.lanes.iter().all(Option::is_some));
    }
    let calls = effects(&server).calls.lock().unwrap().clone();
    assert_eq!(
        &calls[..7],
        &[
            ("capture", 1),
            ("capture", 2),
            ("capture", 3),
            ("cancel", 1),
            ("cancel", 2),
            ("cancel", 3),
            ("join", 1)
        ]
    );
    assert_eq!(server.join_reference(r, None), Err(libc::EDEADLK));
    effects(&server).join_error.store(0, Ordering::SeqCst);
    assert!(server.stop_lanes(r).is_ok());
    assert!(
        server
            .lock()
            .resolve(r)
            .unwrap()
            .lanes
            .iter()
            .all(Option::is_none)
    );
}
#[test]
fn session_expiry_reclaims_idle_but_never_an_active_worker() {
    let server = server();
    let r = prepare(&server, false, true);
    {
        let mut s = server.lock();
        let e = s.resolve_mut(r).unwrap();
        e.session.deadline = 99.;
    }
    server.expire();
    assert!(
        server
            .lock()
            .resolve(r)
            .unwrap()
            .session
            .filesystem
            .is_some()
    );
    server.lock().resolve_mut(r).unwrap().worker.running = false;
    server.expire();
    assert!(server.lock().resolve(r).unwrap().session.invalidated());
    let r = prepare(&server, false, true);
    {
        let mut s = server.lock();
        let e = s.resolve_mut(r).unwrap();
        e.worker.running = false;
        e.session.resumable = false;
    }
    server.expire();
    assert!(server.lock().resolve(r).unwrap().session.invalidated());
}
#[test]
fn proof_receipt_publishes_only_striped_readiness_before_send_and_rolls_back_failure() {
    for striped in [false, true] {
        for writable in [false, true] {
            let server = server();
            let r = prepare(&server, striped, writable);
            let mut ch = TestChannel {
                owner: Arc::as_ptr(&server),
                id: 1,
            };
            let channel = Channel(ptr::from_mut(&mut ch).cast());
            let mut proof = [0; 80];
            assert!(
                crate::server::connection::accept_proof(
                    &server,
                    Role::Primary(r),
                    channel,
                    striped,
                    true,
                    writable,
                    &mut proof,
                    100.
                )
                .is_ok()
            );
            assert_eq!(*effects(&server).ready.lock().unwrap(), vec![striped]);
            assert_eq!(
                u32::from_be_bytes(proof[8..12].try_into().unwrap()) as u64,
                protocol::TLShareRDMAProofAccepted as u64
            );
            {
                let s = server.lock();
                let e = s.resolve(r).unwrap();
                assert!(e.connected && e.has_transport);
            }
            server.observe(Role::Primary(r), false, writable, false, channel);
            server.lock().resolve_mut(r).unwrap().authorized = false;
            assert_eq!(
                crate::server::connection::accept_proof(
                    &server,
                    Role::Primary(r),
                    channel,
                    striped,
                    true,
                    writable,
                    &mut proof,
                    100.
                ),
                Err(libc::EACCES)
            );
            assert_eq!(effects(&server).ready.lock().unwrap().len(), 1);
            server.lock().resolve_mut(r).unwrap().authorized = true;
            effects(&server)
                .write_error
                .store(libc::EPIPE, Ordering::SeqCst);
            assert_eq!(
                crate::server::connection::accept_proof(
                    &server,
                    Role::Primary(r),
                    channel,
                    striped,
                    true,
                    writable,
                    &mut proof,
                    100.
                ),
                Err(libc::EPIPE)
            );
            let s = server.lock();
            let e = s.resolve(r).unwrap();
            assert!(!e.connected && !e.has_transport);
        }
    }
}
#[test]
fn auxiliary_admission_rejects_mismatched_routes_flags_lanes_and_credentials() {
    for writable in [false, true] {
        let server = server();
        let r = prepare(&server, true, writable);
        let mut s = server.lock();
        let e = s.resolve_mut(r).unwrap();
        e.connected = true;
        let hello = lane_hello(e);
        for at in [8, 32, 48, 64] {
            let mut bad = hello.clone();
            bad.0[at] ^= 1;
            assert_eq!(
                server.start_lane(e, r, Channel(ptr::null_mut()), bad),
                Err(libc::EACCES)
            );
        }
        for geometry in [0, 1u32 << 16, (2u32 << 16) | 2, (5u32 << 16) | 1] {
            let mut bad = hello.clone();
            bad.0[12..16].copy_from_slice(&geometry.to_be_bytes());
            assert_eq!(
                server.start_lane(e, r, Channel(ptr::null_mut()), bad),
                Err(libc::EACCES)
            );
        }
        for at in [96, 112] {
            let mut bad = hello.clone();
            bad.0[at..at + 16].copy_from_slice(&e.hello.0[at..at + 16]);
            assert_eq!(
                server.start_lane(e, r, Channel(ptr::null_mut()), bad),
                Err(libc::EACCES)
            );
        }
        // Valid admission reaches the actual native launch; a failed launch
        // leaves no membership or retained channel in the row.
        assert_eq!(
            server.start_lane(e, r, Channel(ptr::null_mut()), hello.clone()),
            Err(libc::EAGAIN)
        );
        assert!(e.lanes[0].is_none());
        let mut existing = hello.clone();
        existing.0[96] = 5;
        existing.0[112] = 6;
        e.lanes[0] = Some(Lane {
            channel: Channel(ptr::null_mut()),
            hello: existing,
            worker: Worker::default(),
            stopping: false,
        });
        assert_eq!(
            server.start_lane(e, r, Channel(ptr::null_mut()), hello),
            Err(libc::EBUSY)
        );
    }
}
#[test]
fn lane_duplicates_live_parent_handles_with_write_and_generation_authority() {
    use std::io::{Read, Write};
    for writable in [false, true] {
        let server = server();
        let r = prepare(&server, true, writable);
        let name = format!(
            "rotorfs-owner-lane-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        );
        let path = std::path::Path::new("/private/tmp").join(&name);
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
            .unwrap();
        file.write_all(b"original").unwrap();
        drop(file);
        let fs = {
            let mut s = server.lock();
            let e = s.resolve_mut(r).unwrap();
            e.connected = true;
            e.lanes[0] = Some(Lane {
                channel: Channel(ptr::null_mut()),
                hello: lane_hello(e),
                worker: Worker::default(),
                stopping: false,
            });
            e.session.filesystem.clone().unwrap()
        };
        let (handle, _) = fs
            .open_handle(
                name.as_bytes(),
                if writable {
                    protocol::TLShareRequestFlagOpenWrite
                } else {
                    protocol::TLShareRequestFlagOpenRead
                } as u32,
            )
            .unwrap();
        let (fd, item) = server
            .lane_descriptor(Role::Lane(r, 0), handle, writable)
            .unwrap();
        assert_eq!(item.size, 8);
        if !writable {
            assert!(
                matches!(server.lane_descriptor(Role::Lane(r,0),handle,true),Err(error) if error==libc::EACCES)
            );
        }
        if writable {
            let before = fs.generation();
            let (committed, generation) = server.lane_commit(Role::Lane(r, 0), handle).unwrap();
            assert_eq!(committed.inode, item.inode);
            // The generation its own stat produced, not a later reading.
            assert_eq!((generation, fs.generation()), (before + 1, before + 1));
        } else {
            assert!(
                matches!(server.lane_commit(Role::Lane(r,0),handle),Err(error) if error==libc::EACCES)
            );
        }
        std::fs::remove_file(&path).unwrap();
        std::fs::write(&path, b"replacement").unwrap();
        let mut original = String::new();
        std::fs::File::from(fd)
            .read_to_string(&mut original)
            .unwrap();
        assert_eq!(original, "original");
        fs.close_handle(handle).unwrap();
        assert!(
            matches!(server.lane_descriptor(Role::Lane(r,0),handle,false),Err(error) if error==libc::EBADF)
        );
        server.lock().resolve_mut(r).unwrap().authorized = false;
        assert!(
            matches!(server.lane_descriptor(Role::Lane(r,0),handle,false),Err(error) if error==libc::EACCES)
        );
        assert!(
            matches!(server.lane_commit(Role::Lane(r,0),handle),Err(error) if error==libc::EACCES)
        );
        std::fs::remove_file(path).unwrap();
    }
}
#[test]
fn stale_admission_and_late_observer_cannot_mutate_replacement() {
    let server = server();
    let old = prepare(&server, false, true);
    let hello = {
        let mut s = server.lock();
        let e = s.resolve_mut(old).unwrap();
        e.worker.running = false;
        e.authorized = false;
        e.active = false;
        e.session.reset();
        e.hello.clone()
    };
    let replacement = server.lock().authorize(identity(), [0; 64]).unwrap();
    assert_ne!(old, replacement);
    assert_eq!(
        server.start_primary(old, identity(), Channel(ptr::null_mut()), hello.clone()),
        Err(libc::EACCES)
    );
    // A current generation reaches native launch and rolls back its failed start.
    assert_eq!(
        server.start_primary(replacement, identity(), Channel(ptr::null_mut()), hello),
        Err(libc::EAGAIN)
    );
    server.observe(
        Role::Primary(old),
        true,
        true,
        false,
        Channel(ptr::null_mut()),
    );
    let s = server.lock();
    let e = s.resolve(replacement).unwrap();
    assert!(!e.active && !e.connected && !e.worker.running && e.channel.is_none());
    assert!(effects(&server).calls.lock().unwrap().is_empty());
}
#[test]
fn revocation_before_install_never_creates_or_publishes_a_session() {
    let server = server();
    let r = prepare(&server, false, true);
    let hello = {
        let mut s = server.lock();
        let e = s.resolve_mut(r).unwrap();
        e.authorized = false;
        e.session.reset();
        e.hello.clone()
    };
    let mut ch = TestChannel {
        owner: Arc::as_ptr(&server),
        id: 1,
    };
    crate::server::connection::run(
        &server,
        Role::Primary(r),
        Channel(ptr::from_mut(&mut ch).cast()),
        hello,
    );
    let s = server.lock();
    let e = s.resolve(r).unwrap();
    assert!(!e.connected && e.session.invalidated());
    let writes = effects(&server).written.lock().unwrap();
    assert_eq!(writes.len(), 1);
    assert_ne!(u32::from_be_bytes(writes[0][8..12].try_into().unwrap()), 0);
    assert!(writes[0][156..204].iter().all(|b| *b == 0));
    assert_eq!(*effects(&server).calls.lock().unwrap(), vec![("finish", 1)]);
}
#[test]
fn terminal_queries_and_refusals_finish_only_after_successful_complete_writes() {
    unsafe extern "C" fn route_list(_: *mut c_void, out: *mut u8) -> c_int {
        // SAFETY: the owner lends one complete route-list output buffer.
        unsafe { ptr::write_bytes(out, 0, size_of::<protocol::TLShareRDMARouteListWire>()) };
        0
    }
    unsafe extern "C" fn fail_route_write(
        channel: *mut c_void,
        bytes: *const u8,
        length: usize,
        deadline: f64,
    ) -> c_int {
        // SAFETY: forwards the same retained test channel and complete byte range.
        let result = unsafe { write(channel, bytes, length, deadline) };
        if length == size_of::<protocol::TLShareRDMARouteListWire>() {
            libc::EPIPE
        } else {
            result
        }
    }
    // Successful query; query with routes; failed route write; ongoing TCP;
    // terminal grant refusal; failed initial write. None creates a real socket.
    for mode in 0..6 {
        let mut server = server();
        let io = &mut Arc::get_mut(&mut server).unwrap().io;
        io.routes = route_list;
        if mode == 2 {
            io.write = fail_route_write;
        }
        let r = prepare(&server, false, true);
        let mut hello = Hello([0; size_of::<protocol::TLShareHelloWire>()]);
        hello.0[0..4].copy_from_slice(&(protocol::TLShareHelloMagic as u32).to_be_bytes());
        hello.0[4..8].copy_from_slice(&(protocol::TLShareProtocolVersion as u32).to_be_bytes());
        let flags = if mode == 3 {
            protocol::TLShareFlagBulkTCP
        } else {
            protocol::TLShareFlagAccessQuery
                | if mode == 1 || mode == 2 {
                    protocol::TLShareFlagRouteList
                } else {
                    0
                }
        };
        hello.0[8..12].copy_from_slice(&(flags as u32).to_be_bytes());
        hello.0[16..32].copy_from_slice(&server.share);
        hello.0[32..48].copy_from_slice(&identity().trust);
        assert!(hello.valid(&server.share));
        if mode == 4 {
            server.lock().resolve_mut(r).unwrap().authorized = false;
        }
        if mode == 5 {
            effects(&server)
                .write_error
                .store(libc::EPIPE, Ordering::SeqCst);
        }
        let mut ch = TestChannel {
            owner: Arc::as_ptr(&server),
            id: 20 + mode,
        };
        let channel = Channel(ptr::from_mut(&mut ch).cast());
        crate::server::connection::run(&server, Role::Primary(r), channel, hello);
        let finished = effects(&server)
            .calls
            .lock()
            .unwrap()
            .iter()
            .filter(|c| c.0 == "finish")
            .count();
        assert_eq!(
            finished,
            usize::from(mode == 0 || mode == 1 || mode == 4),
            "mode {mode}"
        );
        assert_eq!(
            effects(&server).written.lock().unwrap().len(),
            if mode == 1 || mode == 2 { 2 } else { 1 }
        );
        // No reply, admitted or refused, carries the share's size and free
        // space: they go only in a STAT_FS reply.
        let written = effects(&server).written.lock().unwrap();
        let config = written
            .iter()
            .find(|w| w.len() == size_of::<protocol::TLShareConfigWire>())
            .unwrap();
        assert!(config[36..52].iter().all(|b| *b == 0), "mode {mode}");
    }
    for error in [0, libc::EPIPE] {
        let server = server();
        effects(&server).write_error.store(error, Ordering::SeqCst);
        let mut ch = TestChannel {
            owner: Arc::as_ptr(&server),
            id: 30,
        };
        crate::server::connection::reject(
            &server,
            Channel(ptr::from_mut(&mut ch).cast()),
            identity().trust,
        );
        assert_eq!(
            effects(&server).calls.lock().unwrap().len(),
            usize::from(error == 0)
        );
    }
}
#[test]
fn disconnect_reclaims_grace_credentials_even_without_a_live_connection() {
    let server = server();
    let r = prepare(&server, false, true);
    {
        let mut s = server.lock();
        let e = s.resolve_mut(r).unwrap();
        e.worker.running = false;
        e.active = false;
        e.session.deadline = 200.;
    }
    assert_eq!(
        server.disconnect(&identity(), false, Duration::from_millis(10)),
        Err(c"not_connected")
    );
    assert!(server.lock().resolve(r).unwrap().session.invalidated());
    assert!(effects(&server).calls.lock().unwrap().is_empty());
}
#[test]
fn expiry_waits_for_state_lock_and_preserves_reauthorized_active_session() {
    let server = server();
    let old = prepare(&server, false, true);
    let mut state = server.lock();
    let e = state.resolve_mut(old).unwrap();
    e.worker.running = false;
    e.active = false;
    e.session.deadline = 99.;
    let barrier = Arc::new(std::sync::Barrier::new(2));
    let worker = {
        let server = server.clone();
        let barrier = barrier.clone();
        std::thread::spawn(move || {
            barrier.wait();
            server.expire();
        })
    };
    barrier.wait();
    // Reauthorization linearizes before the blocked expiry pass can inspect a row.
    state.entries[old.index] = None;
    let current = state.authorize(identity(), [0; 64]).unwrap();
    let e = state.resolve_mut(current).unwrap();
    e.worker.running = true;
    e.active = true;
    e.session.filesystem = Some(Arc::new(
        filesystem::Session::new(server.root.as_raw_fd(), true, 2).unwrap(),
    ));
    e.session.epoch = current.generation;
    drop(state);
    worker.join().unwrap();
    let state = server.lock();
    assert!(state.resolve(old).is_none());
    let e = state.resolve(current).unwrap();
    assert!(e.authorized && e.active && e.session.filesystem.is_some());
    assert_eq!(e.session.epoch, current.generation);
}

#[test]
fn batch_snapshots_require_live_authority_and_survive_handle_reuse() {
    use std::os::unix::fs::FileExt;
    let server = server();
    let r = prepare(&server, true, false);
    let name = format!(
        "rotorfs-owner-batch-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    );
    let path = std::path::Path::new("/private/tmp").join(&name);
    std::fs::write(&path, b"original").unwrap();
    let fs = {
        let mut state = server.lock();
        let entry = state.resolve_mut(r).unwrap();
        entry.connected = true;
        entry.lanes[0] = Some(Lane {
            channel: Channel(ptr::null_mut()),
            hello: lane_hello(entry),
            worker: Worker::default(),
            stopping: false,
        });
        entry.session.filesystem.clone().unwrap()
    };
    let (handle, _) = fs
        .open_handle(name.as_bytes(), protocol::TLShareRequestFlagOpenRead as u32)
        .unwrap();
    let mut snapshots = Vec::new();
    for role in [Role::Primary(r), Role::Lane(r, 0)] {
        assert!(server.read_batch_admitted(role));
        let (descriptors, _) = server
            .read_batch_descriptors(role, &[handle, handle])
            .unwrap();
        assert_eq!(descriptors.len(), 2);
        assert_eq!(descriptors[0].1.inode, descriptors[1].1.inode);
        assert_eq!(descriptors[0].1.size, 8);
        snapshots.extend(descriptors.into_iter().map(|(fd, _)| fd));
        assert!(
            matches!(server.read_batch_descriptors(role, &[handle, u64::MAX]),
            Err(error) if error == libc::EBADF)
        );
        for fault in 0..4 {
            {
                let mut state = server.lock();
                let entry = state.resolve_mut(r).unwrap();
                match fault {
                    0 => entry.session.epoch += 1,
                    1 => entry.authorized = false,
                    2 => entry.connected = false,
                    _ => entry.generation += 1,
                }
            }
            assert!(!server.read_batch_admitted(role));
            assert!(matches!(server.read_batch_descriptors(role, &[handle]),
                Err(error) if error == libc::EACCES));
            let mut state = server.lock();
            // A changed row generation cannot resolve by the stale reference.
            let entry = state.entries[r.index].as_mut().unwrap();
            entry.session.epoch = r.generation;
            entry.authorized = true;
            entry.connected = true;
            entry.generation = r.generation;
        }
    }
    fs.close_handle(handle).unwrap();
    std::fs::remove_file(&path).unwrap();
    std::fs::write(&path, b"replacement").unwrap();
    let (replacement, _) = fs
        .open_handle(name.as_bytes(), protocol::TLShareRequestFlagOpenRead as u32)
        .unwrap();
    for fd in snapshots {
        let file = std::fs::File::from(fd);
        let mut bytes = [0; 8];
        assert_eq!(file.read_at(&mut bytes, 0).unwrap(), 8);
        assert_eq!(&bytes, b"original");
    }
    fs.close_handle(replacement).unwrap();
    std::fs::remove_file(path).unwrap();
}

fn metadata_hello(e: &Entry, share: &[u8; 16]) -> Hello {
    let mut h = Hello([0; size_of::<protocol::TLShareHelloWire>()]);
    h.0[0..4].copy_from_slice(&(protocol::TLShareHelloMagic as u32).to_be_bytes());
    h.0[4..8].copy_from_slice(&(protocol::TLShareProtocolVersion as u32).to_be_bytes());
    let flags = protocol::TLShareFlagMetadataOnly
        | protocol::TLShareFlagBulkTCP
        | if e.session.writable {
            protocol::TLShareFlagReadWrite
        } else {
            0
        };
    h.0[8..12].copy_from_slice(&(flags as u32).to_be_bytes());
    h.0[16..32].copy_from_slice(share);
    h.0[32..48].copy_from_slice(&e.identity.trust);
    h.0[48..64].copy_from_slice(&e.session.identifier);
    h.0[64..96].copy_from_slice(&e.session.secret);
    h
}
#[test]
fn metadata_authority_binds_exact_live_rdma_parent_and_one_child() {
    for striped in [false, true] {
        for writable in [false, true] {
            let server = server();
            let r = prepare(&server, striped, writable);
            let mut s = server.lock();
            let e = s.resolve_mut(r).unwrap();
            e.connected = true;
            let hello = metadata_hello(e, &server.share);
            // The real admission reaches spawn only after the complete binding succeeds.
            assert_eq!(
                server.start_metadata(e, r, Channel(ptr::null_mut()), hello.clone()),
                Err(libc::EAGAIN)
            );
            assert!(e.metadata.is_none());
            e.metadata = Some(Lane {
                channel: Channel(ptr::null_mut()),
                hello: hello.clone(),
                worker: Worker::default(),
                stopping: false,
            });
            assert!(Server::metadata_authorized(e, r));
            assert_eq!(
                server.start_metadata(e, r, Channel(ptr::null_mut()), hello),
                Err(libc::EBUSY)
            );
            for at in [8, 32, 48, 64] {
                e.metadata.as_mut().unwrap().hello.0[at] ^= 1;
                assert!(!Server::metadata_authorized(e, r));
                e.metadata.as_mut().unwrap().hello.0[at] ^= 1;
            }
            for fault in 0..9 {
                match fault {
                    0 => e.authorized = false,
                    1 => e.active = false,
                    2 => e.connected = false,
                    3 => e.worker.running = false,
                    4 => e.tcp = true,
                    5 => e.session.epoch += 1,
                    6 => e.generation += 1,
                    7 => e.session.writable = !writable,
                    _ => e.session.identity.fingerprint[0] ^= 1,
                }
                assert!(!Server::metadata_authorized(e, r), "fault {fault}");
                e.authorized = true;
                e.active = true;
                e.connected = true;
                e.worker.running = true;
                e.tcp = false;
                e.session.epoch = r.generation;
                e.generation = r.generation;
                e.session.writable = writable;
                e.session.identity = identity();
            }
            e.metadata.as_mut().unwrap().stopping = true;
            assert!(!Server::metadata_authorized(e, r));
            let hello = metadata_hello(e, &server.share);
            e.metadata = None;
            drop(s);
            assert_eq!(
                server.start(Channel(ptr::null_mut()), [b'b'; 64], hello),
                Err(libc::EACCES)
            );
        }
    }
}
#[test]
fn metadata_tls_grant_echoes_parent_identity_without_creating_rdma_resources() {
    let server = server();
    let r = prepare(&server, true, true);
    let mut channel = Box::new(TestChannel {
        owner: Arc::as_ptr(&server),
        id: 4,
    });
    let channel = Channel(ptr::from_mut(&mut *channel).cast());
    let (hello, filesystem) = {
        let mut s = server.lock();
        let e = s.resolve_mut(r).unwrap();
        e.connected = true;
        let hello = metadata_hello(e, &server.share);
        e.metadata = Some(Lane {
            channel,
            hello: hello.clone(),
            worker: Worker::default(),
            stopping: false,
        });
        (hello, e.session.filesystem.clone().unwrap())
    };
    // The fixture endpoint is unavailable. A successful Config proves the role
    // skips QP setup; the transport adapter then deliberately terminates the run.
    crate::server::connection::run(&server, Role::Metadata(r), channel, hello);
    let written = effects(&server).written.lock().unwrap();
    let config = &written[0];
    assert_eq!(u32::from_be_bytes(config[8..12].try_into().unwrap()), 0);
    assert_eq!(
        u32::from_be_bytes(config[12..16].try_into().unwrap()) as u64,
        protocol::TLShareFlagMetadataOnly as u64 | protocol::TLShareFlagReadWrite as u64
    );
    assert_eq!(
        u32::from_be_bytes(config[116..120].try_into().unwrap()) as u64,
        protocol::TLShareTransportTCP as u64
    );
    // The config's fields sit at TLShareConfigWire's offsets.
    let field = |at: usize, length: usize| &config[at..][..length];
    let word = |at: usize| u32::from_be_bytes(field(at, 4).try_into().unwrap()) as u64;
    assert_eq!(
        word(offset_of!(protocol::TLShareConfigWire, ackEveryBatches)),
        protocol::TLShareAckEveryBatches as u64
    );
    assert_eq!(
        word(offset_of!(protocol::TLShareConfigWire, nameLength)),
        server.name.len() as u64
    );
    // No space: the share's size and free space go only in a STAT_FS reply.
    assert_eq!(
        field(offset_of!(protocol::TLShareConfigWire, totalBytes), 8),
        &[0; 8]
    );
    assert_eq!(
        field(offset_of!(protocol::TLShareConfigWire, freeBytes), 8),
        &[0; 8]
    );
    assert_eq!(
        field(offset_of!(protocol::TLShareConfigWire, shareID), 16),
        &server.share
    );
    assert_eq!(
        field(offset_of!(protocol::TLShareConfigWire, trustID), 16),
        &identity().trust
    );
    assert_eq!(
        field(offset_of!(protocol::TLShareConfigWire, sessionID), 16),
        &[3; 16]
    );
    assert_eq!(
        field(offset_of!(protocol::TLShareConfigWire, sessionSecret), 32),
        &[4; 32]
    );
    let s = server.lock();
    assert!(Arc::ptr_eq(
        s.resolve(r).unwrap().session.filesystem.as_ref().unwrap(),
        &filesystem
    ));
    assert!(
        effects(&server).calls.lock().unwrap().is_empty(),
        "sibling must not publish mount telemetry"
    );
}
#[test]
fn metadata_close_shares_handle_ledger_and_preserves_inflight_data_snapshot() {
    use std::os::unix::fs::FileExt;
    let server = server();
    let r = prepare(&server, true, false);
    let name = format!(
        "rotorfs-metadata-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    );
    let path = std::path::Path::new("/private/tmp").join(&name);
    std::fs::write(&path, b"original").unwrap();
    let fs = {
        let mut s = server.lock();
        let e = s.resolve_mut(r).unwrap();
        e.connected = true;
        e.metadata = Some(Lane {
            channel: Channel(ptr::null_mut()),
            hello: metadata_hello(e, &server.share),
            worker: Worker::default(),
            stopping: false,
        });
        e.session.filesystem.clone().unwrap()
    };
    let role = Role::Metadata(r);
    let (handle, _) = server
        .serialize(role, || {
            fs.open_handle(name.as_bytes(), protocol::TLShareRequestFlagOpenRead as u32)
        })
        .unwrap();
    let (mut snapshots, _) = server
        .read_batch_descriptors(Role::Primary(r), &[handle])
        .unwrap();
    assert!(!server.read_batch_admitted(role));
    assert!(
        matches!(server.read_batch_descriptors(role, &[handle]), Err(error) if error == libc::EACCES)
    );
    fs.synchronize(handle, &[]).unwrap();
    server.serialize(role, || fs.close_handle(handle)).unwrap();
    std::fs::remove_file(&path).unwrap();
    std::fs::write(&path, b"replacement").unwrap();
    let (new_handle, _) = fs
        .open_handle(name.as_bytes(), protocol::TLShareRequestFlagOpenRead as u32)
        .unwrap();
    let file = std::fs::File::from(snapshots.remove(0).0);
    let mut bytes = [0; 8];
    assert_eq!(file.read_at(&mut bytes, 0).unwrap(), 8);
    assert_eq!(&bytes, b"original");
    server.lock().resolve_mut(r).unwrap().session.invalidate();
    assert!(!server.admitted(role));
    assert_eq!(
        server.serialize(role, || -> Result<(), c_int> {
            panic!("revoked ledger mutation")
        }),
        Err(libc::EACCES)
    );
    fs.close_handle(new_handle).unwrap();
    std::fs::remove_file(path).unwrap();
}
#[test]
fn metadata_failure_denies_before_cancel_and_parent_joins_child_before_release() {
    let server = server();
    let r = prepare(&server, true, false);
    let mut channels: Vec<_> = (1..=3)
        .map(|id| {
            Box::new(TestChannel {
                owner: Arc::as_ptr(&server),
                id,
            })
        })
        .collect();
    {
        let mut s = server.lock();
        let e = s.resolve_mut(r).unwrap();
        e.connected = true;
        e.channel = Some(Channel(ptr::from_mut(&mut *channels[0]).cast()));
        e.lanes[0] = Some(Lane {
            channel: Channel(ptr::from_mut(&mut *channels[1]).cast()),
            hello: lane_hello(e),
            worker: Worker {
                thread: Some(Thread(2usize as *mut c_void)),
                running: true,
                joining: false,
            },
            stopping: false,
        });
        e.metadata = Some(Lane {
            channel: Channel(ptr::from_mut(&mut *channels[2]).cast()),
            hello: metadata_hello(e, &server.share),
            worker: Worker {
                thread: Some(Thread(3usize as *mut c_void)),
                running: true,
                joining: false,
            },
            stopping: false,
        });
    }
    effects(&server)
        .deny_on_cancel
        .store(true, Ordering::SeqCst);
    server.finish_connection(Role::Metadata(r));
    assert!(!server.admitted(Role::Primary(r)));
    assert!(!server.admitted(Role::Metadata(r)));
    assert!(!server.admitted(Role::Lane(r, 0)));
    assert!(!server.read_batch_admitted(Role::Primary(r)));
    assert_eq!(
        &*effects(&server).calls.lock().unwrap(),
        &[("capture", 1), ("cancel", 1)]
    );
    effects(&server).calls.lock().unwrap().clear();
    effects(&server)
        .join_error
        .store(libc::EDEADLK, Ordering::SeqCst);
    server.finish_connection(Role::Primary(r));
    {
        let s = server.lock();
        let e = s.resolve(r).unwrap();
        assert!(e.metadata.is_some() && e.lanes[0].is_some() && e.channel.is_some());
        assert_eq!(e.fence, Some(libc::EDEADLK));
    }
    assert_eq!(
        &*effects(&server).calls.lock().unwrap(),
        &[
            ("capture", 2),
            ("capture", 3),
            ("cancel", 2),
            ("cancel", 3),
            ("join", 2)
        ]
    );
    effects(&server).join_error.store(0, Ordering::SeqCst);
    effects(&server).calls.lock().unwrap().clear();
    server.finish_connection(Role::Primary(r));
    let calls = effects(&server).calls.lock().unwrap();
    assert!(
        calls.iter().position(|v| *v == ("join", 3)).unwrap()
            < calls.iter().position(|v| *v == ("close", 3)).unwrap()
    );
    assert!(
        calls.iter().position(|v| *v == ("close", 3)).unwrap()
            < calls.iter().position(|v| *v == ("close", 1)).unwrap()
    );
}

#[path = "metadata_tests.rs"]
mod metadata_operations_tests;

#[path = "uplink_tests.rs"]
mod uplink_operations_tests;

#[path = "wire_tests.rs"]
mod wire_model_tests;

#[test]
fn parent_led_metadata_retirement_preserves_single_lane_resume_credentials() {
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
    {
        let mut s = server.lock();
        let e = s.resolve_mut(r).unwrap();
        // connection::disconnected preserves these for an unstriped parent.
        e.connected = false;
        e.session.deadline = 100. + crate::server::TLShareResumeGraceSeconds as f64;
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
    }
    *effects(&server).metadata_finish_on_join.lock().unwrap() = Some((r, 2));
    server.finish_connection(Role::Primary(r));
    let mut hello = {
        let mut s = server.lock();
        let e = s.resolve_mut(r).unwrap();
        assert!(e.metadata.is_none() && !e.worker.running && e.session.resumable);
        assert_eq!(e.session.epoch, r.generation);
        assert_eq!(e.session.identifier, [3; 16]);
        assert_eq!(e.session.secret, [4; 32]);
        assert_eq!(
            e.session.deadline,
            100. + crate::server::TLShareResumeGraceSeconds as f64
        );
        e.active = true;
        e.worker.running = true;
        metadata_hello(e, &server.share)
    };
    hello.0[8..12].copy_from_slice(
        &((protocol::TLShareFlagResume
            | protocol::TLShareFlagBulkTCP
            | protocol::TLShareFlagReadWrite) as u32)
            .to_be_bytes(),
    );
    let channel = Channel(ptr::from_mut(&mut *channels[0]).cast());
    crate::server::connection::run(&server, Role::Primary(r), channel, hello);
    let written = effects(&server).written.lock().unwrap();
    let config = written.last().unwrap();
    assert_eq!(
        &config[8..12],
        &[0; 4],
        "retained parent credentials must still resume"
    );
    assert_eq!(&config[156..172], &[3; 16]);
    assert_eq!(&config[172..204], &[4; 32]);
}

/// The production server over socketpair channels: host.rs's effects, the
/// unchanged wire protocol, and a client on the other end of each channel.
/// No registry records or test-only entry points.
mod production {
    use super::super::super::host::{
        self, HostConfig, Peer, ServerChannel,
        tests::{EventFile, FINGERPRINT, Gate, SOCKETS, Socket, peer, socket_pair},
    };
    use super::*;
    use crate::big_endian::{u32_at, u64_at};
    use crate::channel::ChannelIo;
    use std::{
        ffi::CString,
        io::{Read, Write},
        os::{
            fd::{FromRawFd, OwnedFd},
            unix::net::UnixStream,
        },
        sync::atomic::AtomicU64,
    };

    /// A running server, its event lines, and our end of its control
    /// descriptor.
    struct Hosted {
        server: *const Server,
        events: EventFile,
        _control: OwnedFd,
    }
    impl Hosted {
        fn server(&self) -> &Server {
            // SAFETY: the test's live server until destroy succeeds.
            unsafe { &*self.server }
        }
        fn destroy(&self) -> c_int {
            // SAFETY: the test's server, raced by no other call; success
            // consumes it, and the test uses it no more.
            unsafe { host::destroy(self.server) }
        }
    }
    struct Share<'a> {
        root: OwnedFd,
        peers: &'a [Peer],
        name: &'a CStr,
        read_only: bool,
        telemetry: Option<&'a CStr>,
        io: Io,
        events: Option<EventFile>,
    }
    impl<'a> Share<'a> {
        fn new(root: OwnedFd, peers: &'a [Peer]) -> Self {
            Self {
                root,
                peers,
                name: c"Owner Test",
                read_only: false,
                telemetry: None,
                io: host::IO,
                events: None,
            }
        }
        fn start(self) -> Hosted {
            let events = self.events.unwrap_or_else(EventFile::new);
            let (control, ours) = socket_pair();
            let config = HostConfig {
                name: self.name.as_ptr(),
                read_only: self.read_only,
                telemetry: self.telemetry.map_or(ptr::null(), CStr::as_ptr),
                ..host::tests::config(&self.root, &events, &control, self.peers)
            };
            // SAFETY: a complete configuration whose pointers live for the call.
            let server = unsafe { host::create(&config, self.io) }.unwrap();
            Hosted {
                server: Arc::into_raw(server),
                events,
                _control: ours,
            }
        }
    }
    const SHARE: [u8; 16] = [8; 16];
    fn hello(trust: [u8; 16], flags: u64) -> [u8; 128] {
        let mut hello = [0; 128];
        hello[0..4].copy_from_slice(&(protocol::TLShareHelloMagic as u32).to_be_bytes());
        hello[4..8].copy_from_slice(&(protocol::TLShareProtocolVersion as u32).to_be_bytes());
        hello[8..12].copy_from_slice(&(flags as u32).to_be_bytes());
        hello[16..32].copy_from_slice(&SHARE);
        hello[32..48].copy_from_slice(&trust);
        hello
    }
    fn resume(trust: [u8; 16], config: &[u8; 204]) -> [u8; 128] {
        let mut hello = hello(
            trust,
            protocol::TLShareFlagBulkTCP as u64 | protocol::TLShareFlagResume as u64,
        );
        hello[48..96].copy_from_slice(&config[156..204]);
        hello
    }
    /// Hands `socket` to the server: Err with the server's refusal, the
    /// channel freed.
    fn admit(server: &Server, socket: Socket) -> Result<(), c_int> {
        let channel = socket.into_channel();
        // SAFETY: the live server and a channel of the socket table.
        match unsafe { host::accept(server, channel) } {
            0 => Ok(()),
            error => {
                // SAFETY: the refused channel is still ours.
                drop(unsafe { Box::from_raw(channel.cast::<Socket>()) });
                Err(error)
            }
        }
    }
    /// A session's client end and the server's configuration reply.
    fn connect(
        server: &Server,
        fingerprint: &[u8; 64],
        hello: &[u8; 128],
    ) -> (UnixStream, [u8; 204]) {
        connect_arriving(server, fingerprint, None, hello)
    }
    /// The same, over a channel the host saw arrive over `arrival`.
    fn connect_arriving(
        server: &Server,
        fingerprint: &[u8; 64],
        arrival: Option<&'static CStr>,
        hello: &[u8; 128],
    ) -> (UnixStream, [u8; 204]) {
        let (ours, theirs) = socket_pair();
        let socket = Socket::new(ours, *fingerprint);
        let socket = match arrival {
            Some(name) => socket.arriving(name),
            None => socket,
        };
        admit(server, socket).unwrap();
        let mut client = UnixStream::from(theirs);
        client.write_all(hello).unwrap();
        let mut config = [0; 204];
        client.read_exact(&mut config).unwrap();
        (client, config)
    }
    fn ended(client: &mut UnixStream) -> bool {
        let mut byte = [0];
        client.read(&mut byte).unwrap_or(0) == 0
    }
    /// One request and its response header.
    fn request(
        client: &mut UnixStream,
        operation: u64,
        flags: u64,
        handle: u64,
        offset: u64,
        length: u64,
        path: &[u8],
    ) -> [u8; 128] {
        static NEXT: AtomicU64 = AtomicU64::new(1000);
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        let mut wire = [0; 72];
        wire[0..4].copy_from_slice(&(protocol::TLShareRequestMagic as u32).to_be_bytes());
        wire[4..8].copy_from_slice(&(protocol::TLShareProtocolVersion as u32).to_be_bytes());
        wire[8..12].copy_from_slice(&(operation as u32).to_be_bytes());
        wire[12..16].copy_from_slice(&(flags as u32).to_be_bytes());
        wire[16..24].copy_from_slice(&id.to_be_bytes());
        wire[24..32].copy_from_slice(&handle.to_be_bytes());
        wire[40..48].copy_from_slice(&offset.to_be_bytes());
        wire[48..56].copy_from_slice(&length.to_be_bytes());
        wire[60..64].copy_from_slice(&(path.len() as u32).to_be_bytes());
        client.write_all(&wire).unwrap();
        client.write_all(path).unwrap();
        let mut response = [0; size_of::<protocol::TLShareResponseWire>()];
        client.read_exact(&mut response).unwrap();
        assert_eq!(
            u32_at(&response, 0) as u64,
            protocol::TLShareResponseMagic as u64
        );
        assert_eq!(u64_at(&response, 16), id);
        response
    }
    /// One Changes request (share opcode 16) for the journal `journal` at
    /// `cursor`, with `flags`, `offset`, `length`, `mode` and the body
    /// `path`, all empty for a poll, and its response header and payload.
    #[allow(clippy::too_many_arguments)]
    fn changes(
        client: &mut UnixStream,
        flags: u32,
        journal: u64,
        cursor: u64,
        offset: u64,
        length: u64,
        mode: u32,
        path: &[u8],
    ) -> ([u8; 128], Vec<u8>) {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        let mut wire = [0; 72];
        wire[0..4].copy_from_slice(&(protocol::TLShareRequestMagic as u32).to_be_bytes());
        wire[4..8].copy_from_slice(&(protocol::TLShareProtocolVersion as u32).to_be_bytes());
        wire[8..12].copy_from_slice(&(protocol::TLShareOperationChanges).to_be_bytes());
        wire[12..16].copy_from_slice(&flags.to_be_bytes());
        wire[16..24].copy_from_slice(&id.to_be_bytes());
        wire[24..32].copy_from_slice(&journal.to_be_bytes());
        wire[32..40].copy_from_slice(&cursor.to_be_bytes());
        wire[40..48].copy_from_slice(&offset.to_be_bytes());
        wire[48..56].copy_from_slice(&length.to_be_bytes());
        wire[56..60].copy_from_slice(&mode.to_be_bytes());
        wire[60..64].copy_from_slice(&(path.len() as u32).to_be_bytes());
        client.write_all(&wire).unwrap();
        client.write_all(path).unwrap();
        let mut response = [0; size_of::<protocol::TLShareResponseWire>()];
        client.read_exact(&mut response).unwrap();
        assert_eq!(u64_at(&response, 16), id);
        let mut payload = vec![0; u32_at(&response, 108) as usize];
        if u32_at(&response, 8) == 0 {
            client.read_exact(&mut payload).unwrap();
        }
        (response, payload)
    }
    fn data(
        client: &mut UnixStream,
        response: &[u8],
        sequence: u64,
        offset: u64,
        payload: &[u8],
        checksum: u32,
    ) {
        let mut header = [0; size_of::<protocol::TLShareDataHeader>()];
        crate::frame::DataHeader::new(
            u64_at(response, 16),
            sequence,
            offset,
            payload.len() as u32,
            checksum,
        )
        .encode(&mut header);
        client.write_all(&header).unwrap();
        client.write_all(payload).unwrap();
    }
    fn control(
        request: u8,
        command: u64,
        trust: [u8; 16],
        fingerprint: &[u8; 64],
        device: &[u8],
    ) -> [u8; 188] {
        let mut wire = [0; 188];
        wire[0..4].copy_from_slice(&(protocol::TLShareServerControlMagic as u32).to_be_bytes());
        wire[4..8].copy_from_slice(&(protocol::TLShareServerControlVersion as u32).to_be_bytes());
        wire[8..12].copy_from_slice(&(command as u32).to_be_bytes());
        wire[27] = request;
        wire[28..44].copy_from_slice(&SHARE);
        wire[44..60].copy_from_slice(&trust);
        wire[60..124].copy_from_slice(fingerprint);
        wire[124..124 + device.len()].copy_from_slice(device);
        wire
    }
    fn count(text: &str, needle: &str) -> usize {
        text.matches(needle).count()
    }
    struct Directory(std::path::PathBuf);
    impl Directory {
        fn new(name: &str) -> Self {
            static NEXT: AtomicU64 = AtomicU64::new(0);
            let path = std::path::PathBuf::from(format!(
                "/private/tmp/rotorfs-owner-{name}-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            std::fs::create_dir(&path).unwrap();
            Self(path)
        }
        fn root(&self) -> OwnedFd {
            std::fs::File::open(&self.0).unwrap().into()
        }
    }
    impl Drop for Directory {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }
    fn trust(index: u8) -> [u8; 16] {
        peer(index).trust
    }

    /// A TCP session writes and reads, resumes, is revoked and readmitted
    /// fresh; the server counts the read and the committed write on its
    /// page, and every session event carries the page's session and counters.
    #[test]
    fn production_server_serves_resumes_revokes_and_counts() {
        let directory = Directory::new("serve");
        let contents = b"production owner retained handle\0";
        std::fs::write(directory.0.join("data"), contents).unwrap();
        // The server's page lives beside the share, not in it.
        let page = CString::new(format!("{}.page", directory.0.display())).unwrap();
        let mut peers = [peer(0), peer(1)];
        for peer in &mut peers {
            peer.fingerprint = *FINGERPRINT;
        }
        let hosted = Share {
            telemetry: Some(&page),
            ..Share::new(directory.root(), &peers)
        }
        .start();
        let server = hosted.server();
        let (mut client, first) = connect(
            server,
            FINGERPRINT,
            &hello(
                trust(0),
                protocol::TLShareFlagBulkTCP as u64 | protocol::TLShareFlagReadWrite as u64,
            ),
        );
        assert_eq!(u32_at(&first, 8), 0);
        assert_eq!(
            u32_at(&first, 116) as u64,
            protocol::TLShareTransportTCP as u64
        );
        assert_eq!(u32_at(&first, 32), 10);
        let opened = request(
            &mut client,
            protocol::TLShareOperationOpen as u64,
            protocol::TLShareRequestFlagOpenRead as u64,
            0,
            0,
            0,
            b"data",
        );
        assert_eq!(u32_at(&opened, 8), 0);
        let handle = u64_at(&opened, 24);
        assert_ne!(handle, 0);
        // One committed TCP write past the contents the read below checks.
        let writer = request(
            &mut client,
            protocol::TLShareOperationOpen as u64,
            protocol::TLShareRequestFlagOpenWrite as u64,
            0,
            0,
            0,
            b"data",
        );
        assert_eq!(u32_at(&writer, 8), 0);
        let appended = b"tail\0";
        let ready = request(
            &mut client,
            protocol::TLShareOperationWrite as u64,
            0,
            u64_at(&writer, 24),
            contents.len() as u64,
            appended.len() as u64,
            b"",
        );
        assert_eq!(u32_at(&ready, 8), 0);
        data(
            &mut client,
            &ready,
            0,
            contents.len() as u64,
            appended,
            crate::crc::checksum(appended),
        );
        let mut committed = [0; size_of::<protocol::TLShareResponseWire>()];
        client.read_exact(&mut committed).unwrap();
        assert_eq!(u32_at(&committed, 8), 0);
        assert_eq!(u64_at(&committed, 40), appended.len() as u64);
        drop(client);
        let (mut client, reply) = connect(server, FINGERPRINT, &resume(trust(0), &first));
        assert_eq!(u32_at(&reply, 8), 0);
        assert_eq!(reply[156..172], first[156..172]);
        let read = request(
            &mut client,
            protocol::TLShareOperationRead as u64,
            0,
            handle,
            0,
            contents.len() as u64,
            b"",
        );
        assert_eq!(u32_at(&read, 8), 0);
        let mut frame = [0; size_of::<protocol::TLShareDataHeader>()];
        let mut bytes = [0; 33];
        client.read_exact(&mut frame).unwrap();
        client.read_exact(&mut bytes).unwrap();
        assert_eq!(&bytes, contents);
        assert_eq!(u32_at(&frame, 36), crate::crc::checksum(&bytes));
        server.control(&control(
            1,
            protocol::TLShareServerControlRemoveTrustedPeer as u64,
            trust(0),
            FINGERPRINT,
            b"",
        ));
        assert!(ended(&mut client));
        let (_, reply) = connect(server, FINGERPRINT, &resume(trust(0), &first));
        assert_eq!(u32_at(&reply, 8), libc::EACCES as u32);
        server.control(&control(
            2,
            protocol::TLShareServerControlAddTrustedPeer as u64,
            trust(0),
            FINGERPRINT,
            b"",
        ));
        let (_, reply) = connect(server, FINGERPRINT, &resume(trust(0), &first));
        assert_eq!(u32_at(&reply, 8), libc::EACCES as u32);
        let (mut client, reply) = connect(
            server,
            FINGERPRINT,
            &hello(
                trust(0),
                protocol::TLShareFlagBulkTCP as u64 | protocol::TLShareFlagReadWrite as u64,
            ),
        );
        assert_eq!(u32_at(&reply, 8), 0);
        assert_ne!(reply[156..172], first[156..172]);
        let stale = request(
            &mut client,
            protocol::TLShareOperationStat as u64,
            0,
            handle,
            0,
            0,
            b"",
        );
        assert_eq!(u32_at(&stale, 8), libc::EBADF as u32);
        // A write refused after its ready response (the payload's checksum
        // is wrong) ends this session and is left off the page.
        let writer = request(
            &mut client,
            protocol::TLShareOperationOpen as u64,
            protocol::TLShareRequestFlagOpenWrite as u64,
            0,
            0,
            0,
            b"data",
        );
        let ready = request(
            &mut client,
            protocol::TLShareOperationWrite as u64,
            0,
            u64_at(&writer, 24),
            contents.len() as u64,
            appended.len() as u64,
            b"",
        );
        assert_eq!(u32_at(&ready, 8), 0);
        data(
            &mut client,
            &ready,
            0,
            contents.len() as u64,
            appended,
            crate::crc::checksum(appended) ^ 1,
        );
        let mut refused = [0; size_of::<protocol::TLShareResponseWire>()];
        client.read_exact(&mut refused).unwrap();
        assert_eq!(u32_at(&refused, 8), libc::EBADMSG as u32);
        drop(client);
        assert_eq!(hosted.destroy(), 0);
        let output = hosted.events.text();
        assert!(output.contains("session_connected") && output.contains("session_disconnected"));
        assert!(output.contains("\"success\":true"));
        // The page outlives the server: it counted the read and the
        // committed write, and every session event carries its session and
        // counters.
        let mut reader = crate::telemetry::NativeReader {
            descriptor: -1,
            page: ptr::null(),
        };
        let (mut session, mut read_bytes, mut written_bytes) = ([0; 16], 0, 0);
        // SAFETY: a terminated path, the test's reader and outputs.
        unsafe {
            assert_eq!(
                crate::telemetry::RotorFSTelemetryReaderOpen(page.as_ptr(), &mut reader),
                0
            );
            assert_eq!(
                crate::telemetry::RotorFSTelemetryReaderRead(
                    &reader,
                    &mut session,
                    &mut read_bytes,
                    &mut written_bytes
                ),
                0
            );
            crate::telemetry::RotorFSTelemetryReaderClose(&mut reader);
        }
        assert_eq!((read_bytes, written_bytes), (33, 5));
        let session = String::from_utf8(host::uuid(&session).to_vec()).unwrap();
        assert_eq!(
            count(&output, &format!("\"telemetrySessionID\":\"{session}\"")),
            count(&output, "\"event\":\"session_")
        );
        assert!(
            count(
                &output,
                "\"telemetryReadBytes\":33,\"telemetryWrittenBytes\":5}"
            ) >= 1
        );
        std::fs::remove_file(page.to_str().unwrap()).unwrap();
    }

    /// A TCP session polls the share's change journal (share opcode 16):
    /// Reset while no stream runs, which wants one; once one starts, Reset
    /// with the journal and its head for a client that names no journal,
    /// then the directories where names appeared after the cursor, and
    /// ENOTSUP once the stream stops for good. Each reply carries the
    /// session's generation, which a create moved. A request with flags, a
    /// path, an offset, a length or a mode is refused (EINVAL), and the
    /// session goes on.
    #[test]
    fn tcp_session_polls_the_change_journal() {
        use std::os::unix::{ffi::OsStrExt, fs::MetadataExt};
        let directory = Directory::new("changes");
        std::fs::create_dir(directory.0.join("sub")).unwrap();
        let sub = std::fs::metadata(directory.0.join("sub")).unwrap().ino();
        let mut peers = [peer(0)];
        peers[0].fingerprint = *FINGERPRINT;
        let hosted = Share::new(directory.root(), &peers).start();
        let server = hosted.server();
        let (mut client, config) = connect(
            server,
            FINGERPRINT,
            &hello(
                trust(0),
                protocol::TLShareFlagBulkTCP as u64 | protocol::TLShareFlagReadWrite as u64,
            ),
        );
        assert_eq!(u32_at(&config, 8), 0);
        let (dormant, none) = changes(&mut client, 0, 0, 0, 0, 0, 0, b"");
        assert_eq!(u32_at(&dormant, 8), 0);
        assert_eq!(
            u32_at(&dormant, 80) as u64,
            protocol::TLShareChangesReset as u64
        );
        assert!(none.is_empty());
        // SAFETY: the test's live server.
        assert!(unsafe { host::RotorFSServerChangesWanted(hosted.server) });
        // SAFETY: the test's live server; a stream start has no events.
        unsafe { host::RotorFSServerNoteChanges(hosted.server, ptr::null(), 0, true) };
        let created = request(
            &mut client,
            protocol::TLShareOperationCreateFile as u64,
            0,
            0,
            0,
            0,
            b"made",
        );
        assert_eq!(u32_at(&created, 8), 0);
        let generation = u64_at(&created, 32);
        assert_ne!(generation, 1);
        let (first, none) = changes(&mut client, 0, 0, 0, 0, 0, 0, b"");
        assert_eq!(u32_at(&first, 8), 0);
        let journal = u64_at(&first, 24);
        let cursor = u64_at(&first, 40);
        assert_ne!(journal, 0);
        assert_eq!(
            u32_at(&first, 80) as u64,
            protocol::TLShareChangesReset as u64
        );
        assert_eq!((u64_at(&first, 48), u32_at(&first, 108)), (0, 0));
        assert!(none.is_empty());
        assert_eq!(u64_at(&first, 32), generation);
        let path = CString::new(directory.0.join("sub/new").as_os_str().as_bytes()).unwrap();
        let named = [host::Change {
            path: path.as_ptr(),
            flags: 0x100, // kFSEventStreamEventFlagItemCreated
        }];
        // SAFETY: the test's live server and an event whose path outlives
        // the call.
        unsafe { host::RotorFSServerNoteChanges(hosted.server, named.as_ptr(), 1, true) };
        for (flags, offset, length, mode, path) in [
            (1, 0, 0, 0, &b""[..]),
            (0, 0, 0, 0, b"sub"),
            (0, 1, 0, 0, b""),
            (0, 0, 1, 0, b""),
            (0, 0, 0, 1, b""),
        ] {
            let (refused, _) = changes(
                &mut client,
                flags,
                journal,
                cursor,
                offset,
                length,
                mode,
                path,
            );
            assert_eq!(
                u32_at(&refused, 8),
                libc::EINVAL as u32,
                "flags {flags} offset {offset} length {length} mode {mode} path {path:?}"
            );
        }
        let (reply, directories) = changes(&mut client, 0, journal, cursor, 0, 0, 0, b"");
        assert_eq!(u32_at(&reply, 8), 0);
        assert_eq!(
            (u64_at(&reply, 24), u64_at(&reply, 40), u32_at(&reply, 80)),
            (journal, cursor + 1, 0)
        );
        assert_eq!((u64_at(&reply, 48), u32_at(&reply, 108)), (1, 16));
        // A plain entry: the inode, flags 0 and no name.
        assert_eq!(
            directories,
            [
                &sub.to_be_bytes()[..],
                &0u32.to_be_bytes(),
                &0u32.to_be_bytes()
            ]
            .concat()
        );
        assert_eq!(u64_at(&reply, 32), generation);
        let (current, none) = changes(&mut client, 0, journal, cursor + 1, 0, 0, 0, b"");
        assert_eq!(u32_at(&current, 8), 0);
        assert_eq!(
            (u64_at(&current, 40), u64_at(&current, 48)),
            (cursor + 1, 0)
        );
        assert!(none.is_empty());
        // SAFETY: the test's live server; a stop has no events.
        unsafe { host::RotorFSServerNoteChanges(hosted.server, ptr::null(), 0, false) };
        let (stopped, _) = changes(&mut client, 0, journal, cursor + 1, 0, 0, 0, b"");
        assert_eq!(u32_at(&stopped, 8), libc::ENOTSUP as u32);
        drop(client);
        assert_eq!(hosted.destroy(), 0);
    }

    /// Admission is per fingerprint and bounded, a revocation reaches a hello
    /// still being read, and destroy ends idle admissions without waiting
    /// out their hello reads.
    #[test]
    fn admissions_are_bounded_revocable_and_ended_by_destroy() {
        let peers = [peer(0), peer(1)];
        let hosted = Share::new(host::tests::temporary_root(), &peers).start();
        let server = hosted.server();
        let (unknown, _) = socket_pair();
        assert_eq!(
            admit(server, Socket::new(unknown, [b'c'; 64])),
            Err(libc::EACCES)
        );
        // A hello read waits at the gate while another peer is admitted and
        // the first is revoked.
        let gate = Gate::armed();
        let (ours, theirs) = socket_pair();
        admit(
            server,
            Socket::new(ours, peers[0].fingerprint).gated(Arc::clone(&gate)),
        )
        .unwrap();
        gate.wait_for_arrival();
        let (_, reply) = connect(
            server,
            &peers[1].fingerprint,
            &hello(trust(1), protocol::TLShareFlagAccessQuery as u64),
        );
        assert_eq!(u32_at(&reply, 8), 0);
        let mut gated = UnixStream::from(theirs);
        gated
            .write_all(&hello(trust(0), protocol::TLShareFlagAccessQuery as u64))
            .unwrap();
        server.control(&control(
            1,
            protocol::TLShareServerControlRemoveTrustedPeer as u64,
            trust(0),
            &peers[0].fingerprint,
            b"",
        ));
        gate.release();
        let mut reply = [0; 204];
        gated.read_exact(&mut reply).unwrap();
        assert_eq!(u32_at(&reply, 8), libc::EACCES as u32);
        // The query's admission is joined before the per-fingerprint pool
        // fills.
        let deadline = host::seconds() + 5.;
        let mut idle = Vec::new();
        while idle.len() < crate::server::TLShareServerMaximumAdmissionsPerFingerprint as usize {
            // SAFETY: the live server.
            assert_eq!(unsafe { host::RotorFSServerMaintain(server) }, 0);
            let (ours, theirs) = socket_pair();
            match admit(server, Socket::new(ours, peers[1].fingerprint)) {
                Ok(()) => idle.push(UnixStream::from(theirs)),
                Err(error) => {
                    assert_eq!(error, libc::EBUSY);
                    assert!(host::seconds() < deadline);
                    std::thread::sleep(std::time::Duration::from_millis(1));
                }
            }
        }
        let (ours, _) = socket_pair();
        assert_eq!(
            admit(server, Socket::new(ours, peers[1].fingerprint)),
            Err(libc::EBUSY)
        );
        let started = host::seconds();
        assert_eq!(hosted.destroy(), 0);
        assert!(host::seconds() - started < 5.);
        for mut client in idle {
            assert!(ended(&mut client));
        }
    }

    static FAIL_LAUNCH: AtomicBool = AtomicBool::new(false);
    static FAIL_JOIN: AtomicBool = AtomicBool::new(false);
    static RELEASES: AtomicUsize = AtomicUsize::new(0);
    unsafe extern "C" fn failing_launch(
        native: *mut c_void,
        entry: unsafe extern "C" fn(*mut c_void) -> *mut c_void,
        job: *mut c_void,
        error: *mut c_int,
    ) -> *mut c_void {
        if FAIL_LAUNCH.load(Ordering::SeqCst) {
            // SAFETY: the owner's exclusive error output.
            unsafe { *error = libc::EAGAIN };
            return ptr::null_mut();
        }
        // SAFETY: forwarded unchanged.
        unsafe { (host::IO.launch)(native, entry, job, error) }
    }
    unsafe extern "C" fn failing_join(native: *mut c_void, thread: *mut c_void) -> c_int {
        if FAIL_JOIN.load(Ordering::SeqCst) {
            return libc::EDEADLK;
        }
        // SAFETY: forwarded unchanged.
        unsafe { (host::IO.join)(native, thread) }
    }
    unsafe extern "C" fn counted_release(native: *mut c_void) {
        RELEASES.fetch_add(1, Ordering::SeqCst);
        // SAFETY: forwarded unchanged.
        unsafe { (host::IO.release)(native) }
    }

    /// A failed launch refuses its admission; a failed join fences the
    /// server, which refuses new channels and keeps its host, and a destroy
    /// that cannot join its control loop keeps the server for another try.
    #[test]
    fn failed_launch_and_join_fence_the_server() {
        let peers = [peer(0)];
        let hosted = Share {
            io: Io {
                launch: failing_launch,
                join: failing_join,
                release: counted_release,
                ..host::IO
            },
            ..Share::new(host::tests::temporary_root(), &peers)
        }
        .start();
        let server = hosted.server();
        RELEASES.store(0, Ordering::SeqCst);
        FAIL_LAUNCH.store(true, Ordering::SeqCst);
        let (ours, _) = socket_pair();
        assert_eq!(
            admit(server, Socket::new(ours, peers[0].fingerprint)),
            Err(libc::EAGAIN)
        );
        FAIL_LAUNCH.store(false, Ordering::SeqCst);
        let (_, reply) = connect(
            server,
            &peers[0].fingerprint,
            &hello(trust(0), protocol::TLShareFlagBulkTCP as u64),
        );
        assert_eq!(u32_at(&reply, 8), 0);
        FAIL_JOIN.store(true, Ordering::SeqCst);
        assert_eq!(server.stop(), Err(libc::EDEADLK));
        let (ours, _) = socket_pair();
        assert_eq!(
            admit(server, Socket::new(ours, peers[0].fingerprint)),
            Err(libc::EINTR)
        );
        assert_eq!(hosted.destroy(), libc::EDEADLK);
        assert_eq!(RELEASES.load(Ordering::SeqCst), 0);
        FAIL_JOIN.store(false, Ordering::SeqCst);
        assert_eq!(hosted.destroy(), 0);
        assert_eq!(RELEASES.load(Ordering::SeqCst), 1);
    }

    /// Trust follows control records: a session needs its own fingerprint,
    /// a new trust epoch cannot resume an older one's session, a removal
    /// ends its sessions, malformed records are refused, and a read-only
    /// share grants no writes. The events name no credential or share name.
    #[test]
    fn trust_and_control_records_govern_sessions() {
        let peers = [peer(0), peer(1)];
        let events = EventFile::new();
        let hosted = Share {
            name: c"Private owner share name",
            events: Some(events),
            ..Share::new(host::tests::temporary_root(), &peers)
        }
        .start();
        let server = hosted.server();
        let mut fresh = [[0; 204]; 2];
        for mode in 0..3 {
            for t in 0..2 {
                for f in 0..2 {
                    let flags = match mode {
                        0 => protocol::TLShareFlagAccessQuery,
                        1 => protocol::TLShareFlagBulkTCP | protocol::TLShareFlagReadWrite,
                        _ => protocol::TLShareFlagBulkTCP | protocol::TLShareFlagResume,
                    };
                    let mut hello = hello(trust(t), flags as u64);
                    if mode == 2 {
                        hello[48..96].copy_from_slice(&fresh[t as usize][156..204]);
                    }
                    let (_, reply) = connect(server, &peers[f as usize].fingerprint, &hello);
                    let expected = if t == f { 0 } else { libc::EACCES as u32 };
                    assert_eq!(u32_at(&reply, 8), expected);
                    if t == f && mode == 0 {
                        assert_eq!(
                            u32_at(&reply, 12) as u64,
                            protocol::TLShareFlagReadWrite as u64
                        );
                        assert_eq!(u32_at(&reply, 116), 0);
                        assert!(reply[156..204].iter().all(|b| *b == 0));
                    }
                    if t == f && mode == 1 {
                        fresh[t as usize] = reply;
                    }
                }
            }
        }
        let epoch = [3; 16];
        server.control(&control(
            1,
            protocol::TLShareServerControlAddTrustedPeer as u64,
            epoch,
            &peers[0].fingerprint,
            b"rdma_en5",
        ));
        let (_, reply) = connect(server, &peers[0].fingerprint, &resume(epoch, &fresh[0]));
        assert_eq!(u32_at(&reply, 8), libc::EACCES as u32);
        assert_eq!(reply[140..156], epoch);
        let rw = protocol::TLShareFlagBulkTCP as u64 | protocol::TLShareFlagReadWrite as u64;
        let (mut first, _) = connect(server, &peers[0].fingerprint, &hello(trust(0), rw));
        let (mut second, second_config) =
            connect(server, &peers[1].fingerprint, &hello(trust(1), rw));
        // Another fingerprint names no session of this trust.
        server.control(&control(
            2,
            protocol::TLShareServerControlDisconnectPeer as u64,
            trust(0),
            &peers[1].fingerprint,
            b"",
        ));
        let stat = request(
            &mut first,
            protocol::TLShareOperationStat as u64,
            0,
            0,
            0,
            0,
            b"",
        );
        assert_eq!(u32_at(&stat, 8), 0);
        // An active peer's device change is busy.
        server.control(&control(
            3,
            protocol::TLShareServerControlAddTrustedPeer as u64,
            trust(0),
            &peers[0].fingerprint,
            b"rdma_en9",
        ));
        server.control(&control(
            4,
            protocol::TLShareServerControlRemoveTrustedPeer as u64,
            trust(0),
            &peers[0].fingerprint,
            b"",
        ));
        assert!(ended(&mut first));
        let stat = request(
            &mut second,
            protocol::TLShareOperationStat as u64,
            0,
            0,
            0,
            0,
            b"",
        );
        assert_eq!(u32_at(&stat, 8), 0);
        server.control(&control(
            5,
            protocol::TLShareServerControlDisconnectPeer as u64,
            trust(1),
            &peers[1].fingerprint,
            b"",
        ));
        assert!(ended(&mut second));
        let (_, reply) = connect(
            server,
            &peers[1].fingerprint,
            &resume(trust(1), &second_config),
        );
        assert_eq!(u32_at(&reply, 8), libc::EACCES as u32);
        for malformed in 0..4 {
            let mut wire = control(
                6 + malformed,
                protocol::TLShareServerControlAddTrustedPeer as u64,
                epoch,
                &peers[0].fingerprint,
                b"rdma_en5",
            );
            match malformed {
                0 => wire[28] ^= 1,
                1 => wire[44..60].fill(0),
                2 => wire[187] = b'x',
                _ => wire[123] = b'z',
            }
            server.control(&wire);
        }
        server.control(&control(
            10,
            protocol::TLShareServerControlRemoveTrustedPeer as u64,
            trust(0),
            &peers[1].fingerprint,
            b"",
        ));
        assert_eq!(hosted.destroy(), 0);
        let read_only = Share {
            read_only: true,
            events: Some(hosted.events),
            ..Share::new(host::tests::temporary_root(), &peers)
        }
        .start();
        let server = read_only.server();
        let (_, reply) = connect(
            server,
            &peers[0].fingerprint,
            &hello(trust(0), protocol::TLShareFlagAccessQuery as u64),
        );
        assert_eq!((u32_at(&reply, 8), u32_at(&reply, 12)), (0, 0));
        let (mut client, reply) = connect(server, &peers[0].fingerprint, &hello(trust(0), rw));
        assert_eq!((u32_at(&reply, 8), u32_at(&reply, 12)), (0, 0));
        let refused = request(
            &mut client,
            protocol::TLShareOperationCreateFile as u64,
            0,
            0,
            0,
            0,
            b"owner-must-not-create",
        );
        assert_eq!(u32_at(&refused, 8), libc::EROFS as u32);
        drop(client);
        assert_eq!(read_only.destroy(), 0);
        let output = read_only.events.text();
        for text in [
            "share_ready",
            "session_connected",
            "session_disconnected",
            "control_result",
            "not_authorized",
            "wrong_share",
            "not_connected",
            "invalid_request",
            "peer_busy",
            "read_only",
            "read_write",
            "authenticated_tcp",
        ] {
            assert!(output.contains(text), "{text}");
        }
        for text in [
            "sessionID",
            "sessionSecret",
            "Private owner share name",
            "address",
            "127.0.0.1",
        ] {
            assert!(!output.contains(text), "{text}");
        }
    }

    /// Whether `client` reads its end of stream within `milliseconds`: a
    /// poll first, so no read waits on a shutdown.
    fn ends_within(client: &mut UnixStream, milliseconds: c_int) -> bool {
        let mut event = libc::pollfd {
            fd: client.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        // SAFETY: one exclusive poll record.
        let ready = unsafe { libc::poll(&mut event, 1, milliseconds) };
        ready == 1 && ended(client)
    }

    /// A capture's retain still cancels the channel it captured, through the
    /// capture's own descriptor, after the owner let go of its own and the
    /// descriptor number was reused; the reused number is left alone.
    #[test]
    fn cancellation_survives_descriptor_reuse() {
        // Deliberate dup2 reuse must not race unrelated tests opening
        // descriptors. Run this case alone in a child of the same unit-test
        // binary.
        const CHILD: &str = "ROTORFS_OWNER_FD_REUSE_CHILD";
        if std::env::var_os(CHILD).is_none() {
            let output = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "server::owner::lifecycle_tests::production::cancellation_survives_descriptor_reuse",
                    "--test-threads=1",
                ])
                .env(CHILD, "1")
                .output()
                .unwrap();
            // A child that matched no test would also succeed.
            let stdout = String::from_utf8_lossy(&output.stdout);
            assert!(
                output.status.success() && stdout.contains("test result: ok. 1 passed;"),
                "{stdout}\n{}",
                String::from_utf8_lossy(&output.stderr)
            );
            return;
        }
        let (old, old_peer) = socket_pair();
        // The test's own hold of the old socket: closing the capture's
        // descriptor does not end the socket, only a shutdown does.
        let _held = old.try_clone().unwrap();
        let (replacement, replacement_peer) = socket_pair();
        let number = old.as_raw_fd();
        let socket = Socket::new(old, *FINGERPRINT).into_channel();
        let channel = Box::into_raw(Box::new(ServerChannel::new(
            ChannelIo::complete(&SOCKETS).unwrap(),
            socket,
        )));
        let mut error = -1;
        // SAFETY: the live channel; the handle is the capture's own.
        let handle = unsafe { (host::IO.capture)(channel.cast(), &mut error) };
        assert!(!handle.is_null() && error == 0);
        // The owner lets go of its channel without cancelling it, so only the
        // capture's cancel can end the old socket.
        // SAFETY: the owner's channel record and its socket, each freed once.
        unsafe {
            drop(Box::from_raw(channel));
            drop(Box::from_raw(socket.cast::<Socket>()));
        }
        // SAFETY: two open descriptors, in a process with no other test
        // thread to take the free number meanwhile.
        let reused = unsafe { libc::dup2(replacement.as_raw_fd(), number) };
        assert_eq!(reused, number);
        drop(replacement);
        // SAFETY: the reused number is the test's own now.
        let reused = UnixStream::from(unsafe { OwnedFd::from_raw_fd(number) });
        let mut old_peer = UnixStream::from(old_peer);
        assert!(!ends_within(&mut old_peer, 200));
        // SAFETY: the capture's handle, consumed once.
        unsafe { (host::IO.cancel)(handle) };
        (&reused).write_all(b"x").unwrap();
        let mut byte = [0];
        UnixStream::from(replacement_peer)
            .read_exact(&mut byte)
            .unwrap();
        assert_eq!(&byte, b"x");
        assert!(ends_within(&mut old_peer, 5000));
    }

    /// The routes of the channel a query arrived on, as the host's own
    /// effect reads them (ServerChannel::arrival_interface): fe80::N for a
    /// channel that arrived over enN, and no route for one that names none.
    unsafe extern "C" fn arrival_routes(channel: *mut c_void, out: *mut u8) -> c_int {
        // SAFETY: the owner's live channel.
        let arrival = unsafe { &*channel.cast::<ServerChannel>() }.arrival_interface();
        let mut list = [0; size_of::<protocol::TLShareRDMARouteListWire>()];
        list[0..4].copy_from_slice(&(protocol::TLShareRDMARouteListMagic as u32).to_be_bytes());
        list[4..8].copy_from_slice(&(protocol::TLShareProtocolVersion as u32).to_be_bytes());
        if let Some(name) = arrival {
            // SAFETY: arrival_interface returns a terminated name.
            let name = unsafe { CStr::from_ptr(name.as_ptr()) }.to_str().unwrap();
            let unit: u8 = name.strip_prefix("en").unwrap().parse().unwrap();
            list[8..12].copy_from_slice(&1u32.to_be_bytes());
            list[16] = 0xfe;
            list[17] = 0x80;
            list[31] = unit;
        }
        // SAFETY: the owner lends one complete route-list output.
        unsafe { ptr::copy_nonoverlapping(list.as_ptr(), out, list.len()) };
        0
    }

    /// Malformed hellos are refused with no credentials; a route-list query
    /// answers the routes of the channel it arrived on, with no session; an
    /// RDMA hello and an RDMA access query on a Mac with no RDMA device are
    /// refused with ENODEV and no session; a TCP session ends at a frame
    /// that is not a request.
    #[test]
    fn protocol_refusals_and_route_lists() {
        // The RDMA hellos create an endpoint on a server thread, where the
        // made-up librdma finds no device; CREATION keeps the endpoint
        // tests' parked owner out of that creation's reap.
        let _creation = crate::endpoint::tests::CREATION
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let peers = [peer(0)];
        let hosted = Share {
            read_only: true,
            io: Io {
                routes: arrival_routes,
                ..host::IO
            },
            ..Share::new(host::tests::temporary_root(), &peers)
        }
        .start();
        let server = hosted.server();
        let fingerprint = &peers[0].fingerprint;
        for malformed in 0..4 {
            let mut hello = hello(trust(0), protocol::TLShareFlagAccessQuery as u64);
            match malformed {
                0 => hello[16] ^= 1,
                1 => hello[4..8]
                    .copy_from_slice(&(protocol::TLShareProtocolVersion as u32 + 1).to_be_bytes()),
                2 => hello[8..12].copy_from_slice(&(1u32 << 31).to_be_bytes()),
                _ => {
                    hello.fill(0);
                    hello[0..4]
                        .copy_from_slice(&(protocol::TLShareRequestMagic as u32).to_be_bytes());
                    hello[4..8]
                        .copy_from_slice(&(protocol::TLShareProtocolVersion as u32).to_be_bytes());
                    hello[8..12].copy_from_slice(&(protocol::TLShareOperationStat).to_be_bytes());
                }
            }
            let (mut client, reply) = connect(server, fingerprint, &hello);
            assert_eq!(u32_at(&reply, 8), libc::EACCES as u32);
            assert!(reply[172..204].iter().all(|b| *b == 0));
            assert!(ended(&mut client));
        }
        for (arrival, unit) in [(Some(c"en7"), 7), (Some(c"en6"), 6), (None, 0)] {
            let (mut client, reply) = connect_arriving(
                server,
                fingerprint,
                arrival,
                &hello(
                    trust(0),
                    protocol::TLShareFlagAccessQuery as u64 | protocol::TLShareFlagRouteList as u64,
                ),
            );
            assert_eq!(
                u32_at(&reply, 0) as u64,
                protocol::TLShareConfigMagic as u64
            );
            assert_eq!(
                (u32_at(&reply, 8), u32_at(&reply, 12), u32_at(&reply, 116)),
                (0, 0, 0)
            );
            assert_eq!(reply[124..140], SHARE);
            assert_eq!(reply[140..156], trust(0));
            assert!(reply[156..204].iter().all(|b| *b == 0));
            let mut routes = [0; size_of::<protocol::TLShareRDMARouteListWire>()];
            client.read_exact(&mut routes).unwrap();
            let mut expected = [0; 16];
            if unit != 0 {
                expected[0] = 0xfe;
                expected[1] = 0x80;
                expected[15] = unit;
            }
            assert_eq!(u32_at(&routes, 8), u32::from(unit != 0), "{arrival:?}");
            assert_eq!(routes[16..32], expected, "{arrival:?}");
            assert!(routes[32..].iter().all(|b| *b == 0));
            assert!(ended(&mut client));
        }
        for query in [false, true] {
            let mut rdma = hello(
                trust(0),
                if query {
                    protocol::TLShareFlagAccessQuery as u64
                        | protocol::TLShareFlagRequireRDMA as u64
                } else {
                    0
                },
            );
            for (gid, last) in [(96, 1), (112, 2)] {
                rdma[gid] = 0xfe;
                rdma[gid + 1] = 0x80;
                rdma[gid + 15] = last;
            }
            let (mut client, reply) = connect(server, fingerprint, &rdma);
            assert_eq!(
                (u32_at(&reply, 8), u32_at(&reply, 116)),
                (
                    libc::ENODEV as u32,
                    if query {
                        0
                    } else {
                        protocol::TLShareTransportRDMA
                    }
                ),
                "query {query}"
            );
            assert!(reply[156..204].iter().all(|b| *b == 0));
            assert!(ended(&mut client));
        }
        let tcp = hello(trust(0), protocol::TLShareFlagBulkTCP as u64);
        let (mut client, reply) = connect(server, fingerprint, &tcp);
        assert_eq!(u32_at(&reply, 8), 0);
        assert_eq!(
            u32_at(&reply, 116) as u64,
            protocol::TLShareTransportTCP as u64
        );
        client.write_all(&tcp).unwrap();
        assert!(ended(&mut client));
        assert_eq!(hosted.destroy(), 0);
    }

    /// A TCP write whose second frame fails its checksum reports the bytes
    /// that landed, ends the session after one terminal finish, and leaves
    /// the session unresumable.
    #[test]
    fn partial_writes_report_their_landed_bytes_and_end_the_session() {
        let directory = Directory::new("partial");
        std::fs::write(directory.0.join("data"), b"").unwrap();
        let peers = [peer(0)];
        let hosted = Share::new(directory.root(), &peers).start();
        let server = hosted.server();
        let fingerprint = &peers[0].fingerprint;
        let (_, first) = connect(
            server,
            fingerprint,
            &hello(
                trust(0),
                protocol::TLShareFlagBulkTCP as u64 | protocol::TLShareFlagReadWrite as u64,
            ),
        );
        assert_eq!(u32_at(&first, 8), 0);
        let mut wrong = resume(trust(0), &first);
        wrong[64] ^= 1;
        let (_, reply) = connect(server, fingerprint, &wrong);
        assert_eq!(u32_at(&reply, 8), libc::EACCES as u32);
        let (ours, theirs) = socket_pair();
        let socket = Socket::new(ours, *fingerprint);
        let finishes = Arc::clone(&socket.finishes);
        admit(server, socket).unwrap();
        let mut client = UnixStream::from(theirs);
        client.write_all(&resume(trust(0), &first)).unwrap();
        let mut reply = [0; 204];
        client.read_exact(&mut reply).unwrap();
        assert_eq!(u32_at(&reply, 8), 0);
        let opened = request(
            &mut client,
            protocol::TLShareOperationOpen as u64,
            protocol::TLShareRequestFlagOpenWrite as u64,
            0,
            0,
            0,
            b"data",
        );
        assert_eq!(u32_at(&opened, 8), 0);
        let payload = protocol::TLSharePayloadBytes as usize;
        let ready = request(
            &mut client,
            protocol::TLShareOperationWrite as u64,
            0,
            u64_at(&opened, 24),
            0,
            payload as u64 + 17,
            b"",
        );
        assert_eq!(u32_at(&ready, 8), 0);
        let bytes = vec![0x5a; payload];
        data(
            &mut client,
            &ready,
            0,
            0,
            &bytes,
            crate::crc::checksum(&bytes),
        );
        data(&mut client, &ready, 1, payload as u64, &bytes[..17], 1);
        let mut failed = [0; size_of::<protocol::TLShareResponseWire>()];
        client.read_exact(&mut failed).unwrap();
        assert_eq!(u32_at(&failed, 8), libc::EBADMSG as u32);
        assert_eq!(u64_at(&failed, 40), payload as u64);
        assert!(ended(&mut client));
        assert_eq!(finishes.load(Ordering::SeqCst), 1);
        let written = std::fs::read(directory.0.join("data")).unwrap();
        assert_eq!(written.len(), payload);
        assert!(written.iter().all(|b| *b == 0x5a));
        let (_, reply) = connect(server, fingerprint, &resume(trust(0), &first));
        assert_eq!(u32_at(&reply, 8), libc::EACCES as u32);
        assert_eq!(hosted.destroy(), 0);
    }

    /// A CreateFile request for `path` with `mode` (share opcode 3), and its
    /// response header.
    fn create(client: &mut UnixStream, path: &[u8], mode: u32) -> [u8; 128] {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        let mut wire = [0; 72];
        wire[0..4].copy_from_slice(&(protocol::TLShareRequestMagic as u32).to_be_bytes());
        wire[4..8].copy_from_slice(&(protocol::TLShareProtocolVersion as u32).to_be_bytes());
        wire[8..12].copy_from_slice(&protocol::TLShareOperationCreateFile.to_be_bytes());
        wire[16..24].copy_from_slice(&id.to_be_bytes());
        wire[56..60].copy_from_slice(&mode.to_be_bytes());
        wire[60..64].copy_from_slice(&(path.len() as u32).to_be_bytes());
        client.write_all(&wire).unwrap();
        client.write_all(path).unwrap();
        let mut response = [0; size_of::<protocol::TLShareResponseWire>()];
        client.read_exact(&mut response).unwrap();
        assert_eq!(u64_at(&response, 16), id);
        response
    }

    /// A TCP session's file creation answers a writable handle whatever mode
    /// the file is created with, 0 included: a write through it commits, and
    /// it synchronizes and closes, while the file keeps the mode asked for,
    /// less the umask, which refuses a later open for writing.
    #[test]
    fn creation_answers_a_writable_handle_whatever_the_mode() {
        use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
        // SAFETY: scalar query.
        if unsafe { libc::geteuid() } == 0 {
            // The superuser passes every permission check.
            return;
        }
        let directory = Directory::new("create");
        // The permission bits the umask leaves, read from a probe rather than
        // umask(2), which would change it under the tests running beside this.
        let probe = directory.0.join(".umask-probe");
        std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o777)
            .open(&probe)
            .unwrap();
        let allowed = std::fs::metadata(&probe).unwrap().mode() & 0o777;
        std::fs::remove_file(&probe).unwrap();
        let peers = [peer(0)];
        let hosted = Share::new(directory.root(), &peers).start();
        let (mut client, first) = connect(
            hosted.server(),
            &peers[0].fingerprint,
            &hello(
                trust(0),
                protocol::TLShareFlagBulkTCP as u64 | protocol::TLShareFlagReadWrite as u64,
            ),
        );
        assert_eq!(u32_at(&first, 8), 0);
        for (name, mode) in [(&b"none"[..], 0), (&b"readonly"[..], 0o444)] {
            let created = create(&mut client, name, mode);
            assert_eq!(
                (u32_at(&created, 8), u32_at(&created, 80)),
                (0, mode & allowed)
            );
            let handle = u64_at(&created, 24);
            assert_ne!(handle, 0);
            let payload = b"through its creation's handle";
            let ready = request(
                &mut client,
                protocol::TLShareOperationWrite as u64,
                0,
                handle,
                0,
                payload.len() as u64,
                b"",
            );
            assert_eq!(u32_at(&ready, 8), 0);
            data(
                &mut client,
                &ready,
                0,
                0,
                payload,
                crate::crc::checksum(payload),
            );
            let mut committed = [0; size_of::<protocol::TLShareResponseWire>()];
            client.read_exact(&mut committed).unwrap();
            assert_eq!(
                (u32_at(&committed, 8), u64_at(&committed, 40)),
                (0, payload.len() as u64)
            );
            for operation in [
                protocol::TLShareOperationSynchronize,
                protocol::TLShareOperationClose,
            ] {
                let reply = request(&mut client, operation as u64, 0, handle, 0, 0, b"");
                assert_eq!(u32_at(&reply, 8), 0, "opcode {operation}");
            }
            let reopened = request(
                &mut client,
                protocol::TLShareOperationOpen as u64,
                protocol::TLShareRequestFlagOpenWrite as u64,
                0,
                0,
                0,
                name,
            );
            assert_eq!(u32_at(&reopened, 8), libc::EACCES as u32);
            let path = directory.0.join(std::str::from_utf8(name).unwrap());
            assert_eq!(
                std::fs::symlink_metadata(&path).unwrap().mode() & 0o7777,
                mode & allowed
            );
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
            assert_eq!(std::fs::read(&path).unwrap(), payload);
        }
        drop(client);
        assert_eq!(hosted.destroy(), 0);
    }
}
