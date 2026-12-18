//! Sessions that share a link: the server's end of a wire is one link of a
//! registry, the session that brought the queue pair is its first channel
//! (the wire model's own, cell_wire_tests.rs), and the sessions of other
//! connections attach to it through `connection::serve`, the path a
//! connection takes from its hello: admission, the registry's `find` under
//! the connection's fingerprint and the hello's GIDs, the config, Accepted,
//! the session's loop and its detach. Each session has its own server, so
//! its own share, its own TLS channel and its own thread.
//!
//! The client's end is a link too, in a registry of its own, with one
//! scripted channel for each session: it opens READs, checks every DATA
//! cell against the share's file, and sends each read's closing ACK. The
//! server's end draws each channel's number, 2, 4, 6 and on, since its GID
//! is the higher of the route's two, and the client's end opens its channel
//! under the number the session's config names.
//!
//! No test depends on how long a thread takes: each waits for what another
//! thread does by looking again, and fails after `until`'s deadline. A link
//! that must stay asleep has a slice of an hour.
use super::*;
use crate::cells::{
    lane::{Channel as LaneChannel, Outbox},
    link::Landed,
};

/// A link that sleeps as soon as nothing happens, until it is woken.
const ASLEEP: links::Timing = links::Timing {
    warm: 0.,
    slice: Duration::from_secs(3600),
    stall: 1e9,
    clock: crate::queue::monotonic,
};
/// The slots of the scripted client's slab.
const SCRIPTED_SLOTS: usize = 256;

/// What a scripted client's channel is told to read, and what came of it.
struct Reads {
    file: Arc<Vec<u8>>,
    /// The READs still to open, one at a time: (id, handle, offset, length).
    queue: VecDeque<(u64, u64, usize, usize)>,
    /// The open read: its ID, offset and length, and its next cell.
    open: Option<(u64, usize, usize, u64)>,
    /// The closing ACKs still to queue: (id, next). While `hold` is set
    /// none is queued, so a read whose cells all landed stays open at its
    /// server.
    acks: VecDeque<(u64, u64)>,
    hold: bool,
    /// The channel sends an ACK of a read it never opened.
    stray: bool,
    /// Each read that ended, in order: its ID, and its bytes, each checked
    /// against the file, or the status of the FINAL that refused it.
    done: Vec<(u64, Result<usize, u32>)>,
    /// Every call of `end`.
    ended: Vec<(c_int, bool)>,
}
struct Reading(Arc<Mutex<Reads>>);
impl Reading {
    /// Queues a control cell of `kind` with `payload` in `slot`.
    #[allow(clippy::too_many_arguments)]
    fn control(
        pool: &Pool,
        out: &mut Outbox<'_>,
        slot: u16,
        kind: u32,
        id: u64,
        sequence: u64,
        payload: &[u8],
    ) {
        // SAFETY: a slot the channel holds, at least a cell long.
        unsafe {
            ptr::copy_nonoverlapping(payload.as_ptr(), pool.at(slot).add(HEADER), payload.len())
        };
        pool.mark(slot, pool.dirty(slot).max(HEADER + payload.len()));
        let mut header = cell::Header::data(out.channel(), id, 0, 0, payload, false, crc);
        header.kind = kind;
        header.sequence = sequence;
        out.control(slot, header);
    }
}
impl LaneChannel for Reading {
    fn land(&mut self, pool: &Pool, cell: Landed) -> Result<(), c_int> {
        let mut reads = self.0.lock().unwrap();
        let header = cell.header;
        // SAFETY: the cell landed whole in this slot of the live slab.
        let payload = unsafe {
            slice::from_raw_parts(pool.at(cell.slot).add(HEADER), header.payload as usize)
        };
        let file = Arc::clone(&reads.file);
        let (id, offset, length, next) = reads.open.ok_or(libc::EPROTO)?;
        assert_eq!(header.request, id, "a cell of the open read");
        match header.kind {
            DATA => {
                assert_eq!(header.sequence, next);
                let (at, bytes) = cell::read_cell(offset as u64, length as u64, next).unwrap();
                assert_eq!((header.offset, header.payload), (at, bytes));
                assert!(header.intact(payload, crc));
                assert!(payload == &file[at as usize..][..bytes as usize]);
                let cells = cell::cells(length as u64);
                if next + 1 == cells {
                    reads.acks.push_back((id, cells));
                    reads.done.push((id, Ok(length)));
                    reads.open = None;
                } else {
                    reads.open = Some((id, offset, length, next + 1));
                }
            }
            FINAL => {
                assert_ne!(header.flags & REFUSED, 0, "a read's FINAL refuses it");
                assert_eq!(next, 0, "a refused read gets no DATA cell");
                reads.done.push((id, Err(header.status)));
                reads.open = None;
            }
            _ => return Err(libc::EPROTO),
        }
        Ok(())
    }
    fn feed(&mut self, pool: &Pool, out: &mut Outbox<'_>) {
        let mut reads = self.0.lock().unwrap();
        if reads.stray {
            let Some(slot) = out.take() else {
                return;
            };
            Self::control(pool, out, slot, ACK, 1 << 40, 0, &[]);
            reads.stray = false;
        }
        while let Some(&(id, next)) = reads.acks.front().filter(|_| !reads.hold) {
            let Some(slot) = out.take() else {
                return;
            };
            Self::control(pool, out, slot, ACK, id, next, &[]);
            reads.acks.pop_front();
        }
        if reads.open.is_some() {
            return;
        }
        let Some(&(id, handle, offset, length)) = reads.queue.front() else {
            return;
        };
        let Some(slot) = out.take() else {
            return;
        };
        let request = cell::Request {
            operation: protocol::TLShareCellOperationRead,
            handle,
            offset: offset as u64,
            length: length as u64,
            ..cell::Request::default()
        };
        let mut record = [0; size_of::<protocol::TLShareCellRequest>()];
        cell::encode_request(&request, &mut record);
        Self::control(pool, out, slot, REQUEST, id, 0, &record);
        reads.open = Some((id, offset, length, 0));
        reads.queue.pop_front();
    }
    fn end(&mut self, code: c_int, lost: bool) {
        self.0.lock().unwrap().ended.push((code, lost));
    }
    fn busy(&self) -> bool {
        self.0.lock().unwrap().open.is_some()
    }
}

/// The client's end of the wire as a link, with a scripted channel for
/// each session, in the order the sessions opened theirs.
struct Scripted {
    link: Arc<links::Handle>,
    reads: Vec<Arc<Mutex<Reads>>>,
    numbers: Vec<u32>,
    /// The next request ID of each channel.
    next: Vec<u64>,
    device: Option<Box<Device>>,
}
impl Scripted {
    fn new(mut device: Box<Device>) -> Self {
        let setup = endpoint::Setup {
            created: device.created(SCRIPTED_SLOTS * SLOT),
            ..endpoint::Setup::default()
        };
        let key = links::Key {
            fingerprint: [b's'; 64],
            local: route().client_gid(),
            remote: route().server_gid(),
        };
        let link = registry(QUICK)
            .made(key, c"rdma_en1", LINK, setup, Arc::new(Fence::new()), None)
            .unwrap();
        Self {
            link,
            reads: Vec::new(),
            numbers: Vec::new(),
            next: Vec::new(),
            device: Some(device),
        }
    }
    /// Opens the client's channel of the next session, which reads `file`,
    /// under `number`, which the session's server drew: its place among
    /// the channels.
    fn open(&mut self, number: u32, file: &Arc<Vec<u8>>) -> usize {
        let reads = Arc::new(Mutex::new(Reads {
            file: Arc::clone(file),
            queue: VecDeque::new(),
            open: None,
            acks: VecDeque::new(),
            hold: false,
            stray: false,
            done: Vec::new(),
            ended: Vec::new(),
        }));
        let reading = Box::new(Reading(Arc::clone(&reads)));
        self.link.attach_as(number, reading).unwrap();
        self.reads.push(reads);
        self.numbers.push(number);
        self.next.push(100);
        self.reads.len() - 1
    }
    /// Has channel `at` read `length` bytes of `handle` at `offset`: the
    /// read's ID. The client's link is woken, as a thread that gives a
    /// channel cells does.
    fn read(&mut self, at: usize, handle: u64, offset: usize, length: usize) -> u64 {
        self.next[at] += 1;
        let id = self.next[at];
        let mut reads = self.reads[at].lock().unwrap();
        reads.queue.push_back((id, handle, offset, length));
        drop(reads);
        self.link.wake();
        id
    }
    /// The reads of channel `at` that ended, in order.
    fn done(&self, at: usize) -> Vec<(u64, Result<usize, u32>)> {
        self.reads[at].lock().unwrap().done.clone()
    }
    /// Waits until read `id` of channel `at` ended: with what.
    fn ends(&self, at: usize, id: u64) -> Result<usize, u32> {
        until("the read's end", || {
            self.done(at).iter().any(|&(of, _)| of == id)
        });
        let done = self.done(at);
        done.iter().find(|&&(of, _)| of == id).unwrap().1
    }
    /// Holds the closing ACKs of channel `at` back, or lets them go.
    fn hold(&self, at: usize, hold: bool) {
        self.reads[at].lock().unwrap().hold = hold;
        self.link.wake();
    }
    /// Has channel `at` send an ACK of a read it never opened.
    fn stray(&self, at: usize) {
        self.reads[at].lock().unwrap().stray = true;
        self.link.wake();
    }
    /// Detaches every channel, the last of which retires the client's link,
    /// and waits for its thread: the device goes after it.
    fn close(mut self) {
        for &number in &self.numbers {
            let _ = self.link.detach(number);
        }
        self.link.join();
        self.device = None;
    }
}
/// A test that fails leaves the client's link running: it keeps its device.
impl Drop for Scripted {
    fn drop(&mut self) {
        if thread::panicking() {
            std::mem::forget(self.device.take());
        }
    }
}

// The effects of a server whose connections run `connection::serve` here:
// a connection's channel is its `Shared`.
unsafe extern "C" fn reply(channel: *mut c_void, bytes: *const u8, length: usize, _: f64) -> c_int {
    // SAFETY: the connection's channel, and the record its server lends.
    let (shared, bytes) = unsafe { (shared(channel), slice::from_raw_parts(bytes, length)) };
    let mut world = shared.world();
    world.replies.push(bytes.to_vec());
    world.moved = Instant::now();
    0
}
unsafe extern "C" fn finished(channel: *mut c_void, _: f64) -> c_int {
    // SAFETY: the connection's channel.
    unsafe { shared(channel) }.world().finishes += 1;
    0
}
unsafe extern "C" fn no_read(_: *mut c_void, _: *mut u8, _: usize, _: f64) -> c_int {
    unreachable!("an attaching connection runs no route exchange and no proof")
}
unsafe extern "C" fn project(
    _: *mut c_void,
    channel: *mut c_void,
    _: u32,
    out: *mut Transport,
) -> c_int {
    // SAFETY: the connection's channel, which its test holds an Arc of,
    // and the projection the connection asked for.
    unsafe {
        let shared = channel.cast::<Shared>().cast_const();
        Arc::increment_strong_count(shared);
        // The connection's thread is its session's: the server's end.
        HERE.set(Some((Arc::from_raw(shared), SERVER)));
        out.write(projection(channel, &OPERATIONS));
    }
    0
}
/// A server whose connections write their replies into their channel's
/// world and serve their sessions on the wire model's operations, and whose
/// one authorized peer presents the certificate `fingerprint`.
fn wired(fingerprint: u8) -> (Arc<Server>, Reference) {
    let mut server = server();
    let io = &mut Arc::get_mut(&mut server).unwrap().io;
    io.read = no_read;
    io.write = reply;
    io.finish = finished;
    io.transport = project;
    let r = prepare(&server, false, true);
    server.lock().resolve_mut(r).unwrap().identity.fingerprint = [fingerprint; 64];
    (server, r)
}
/// The hello of a session of `server` that attaches to the link `link`
/// over the model's route.
fn attaching(server: &Server, link: [u8; 16]) -> Hello {
    let mut hello = route();
    let flags = protocol::TLShareFlagAttach | protocol::TLShareFlagReadWrite;
    for (at, value) in [
        (0, protocol::TLShareHelloMagic as u32),
        (4, protocol::TLShareProtocolVersion as u32),
        (8, flags as u32),
    ] {
        hello.0[at..at + 4].copy_from_slice(&value.to_be_bytes());
    }
    hello.0[16..32].copy_from_slice(&server.share);
    hello.0[32..48].copy_from_slice(&identity().trust);
    hello.0[128..144].copy_from_slice(&link);
    assert!(hello.valid(&server.share));
    hello
}
/// The words of a config a connection answered.
fn status(config: &[u8]) -> (u32, u32, [u8; 16]) {
    assert_eq!(config.len(), size_of::<protocol::TLShareConfigWire>());
    let word = |at: usize| u32::from_be_bytes(config[at..at + 4].try_into().unwrap());
    assert_eq!(word(0) as u64, protocol::TLShareConfigMagic as u64);
    (word(8), word(120), config[36..52].try_into().unwrap())
}

/// One session that attaches to the model's link: its server, the share's
/// file, its TLS channel, and the thread its connection runs on.
struct Attached<'scope> {
    server: Arc<Server>,
    r: Reference,
    shared: Arc<Shared>,
    path: std::path::PathBuf,
    _file: file_hooks::Installed,
    thread: Option<ScopedJoinHandle<'scope, ()>>,
}
impl<'scope> Attached<'scope> {
    /// Runs the connection of an attaching hello of a new server on its own
    /// thread, in `registry`: `connection::serve`, from the hello on. The
    /// share's file is `file`, and the peer presents `fingerprint`.
    fn connect(
        scope: &'scope thread::Scope<'scope, '_>,
        registry: &'static links::Registry,
        name: &str,
        file: &[u8],
        fingerprint: u8,
        hello: impl FnOnce(&Server) -> Hello,
    ) -> Self {
        Self::on(scope, registry, wired(fingerprint), name, file, hello)
    }
    /// The same, of the server `server`, as the primary of its entry `r`.
    fn on(
        scope: &'scope thread::Scope<'scope, '_>,
        registry: &'static links::Registry,
        (server, r): (Arc<Server>, Reference),
        name: &str,
        file: &[u8],
        hello: impl FnOnce(&Server) -> Hello,
    ) -> Self {
        let name = format!("rotorfs-link-wire-{}-{name}", std::process::id());
        let path = std::path::Path::new("/private/tmp").join(&name);
        std::fs::write(&path, file).unwrap();
        let files = Arc::new(Files::default());
        let claimed = claim_file(&path, &files);
        let shared = Shared::new(1000.);
        let hello = hello(&server);
        let (lent, channel) = (Arc::clone(&server), Arc::clone(&shared));
        let thread = scope.spawn(move || {
            let _closing = Closing(Arc::clone(&channel));
            let native = Channel(Arc::as_ptr(&channel).cast_mut().cast());
            connection::serve(registry, &lent, Role::Primary(r), native, hello);
            HERE.set(None);
        });
        Self {
            server,
            r,
            shared,
            path,
            _file: claimed,
            thread: Some(thread),
        }
    }
    /// Waits for the connection's config: its status, its channel number
    /// and its link ID.
    fn config(&self) -> (u32, u32, [u8; 16]) {
        until("the config", || !self.shared.world().replies.is_empty());
        status(&self.shared.world().replies[0])
    }
    /// Waits until the connection wrote Accepted, and opens the share's
    /// file in the session the connection made: its read handle.
    fn accepted(&self) -> u64 {
        until("Accepted", || self.shared.world().replies.len() == 2);
        let accepted = self.shared.world().replies[1].clone();
        assert_eq!(accepted.len(), 80);
        let word = |at: usize| u32::from_be_bytes(accepted[at..at + 4].try_into().unwrap()) as u64;
        assert_eq!(word(0), protocol::TLShareRDMAProofMagic as u64);
        assert_eq!(word(8), protocol::TLShareRDMAProofAccepted as u64);
        // No queue pair was proved: the record carries no nonce.
        assert_eq!(accepted[16..48], [0; 32]);
        let fs = {
            let state = self.server.lock();
            state.resolve(self.r).unwrap().session.filesystem.clone()
        };
        let name = self.path.file_name().unwrap().as_encoded_bytes();
        let modes = protocol::TLShareRequestFlagOpenRead as u32;
        fs.unwrap().open_handle(name, modes).unwrap().0
    }
    /// The reads the session's server reported served (`World::served`).
    /// The server takes no request behind a read it reported: the
    /// session's next request finds the session idle.
    fn served(&self) -> usize {
        self.shared.world().served()
    }
    /// Revokes the session's peer, as its share's owner does.
    fn revoke(&self) {
        let mut state = self.server.lock();
        state.resolve_mut(self.r).unwrap().authorized = false;
    }
    /// Closes the session's TLS channel, as its client's end does.
    fn hangup(&self) {
        self.shared.world().closed = true;
    }
    /// Waits for the connection's thread: its session ended, its channel
    /// is detached, and the connection has returned.
    fn join(&mut self) {
        self.thread.take().unwrap().join().unwrap();
    }
}
impl Drop for Attached<'_> {
    fn drop(&mut self) {
        // However the test leaves, the connection's session ends.
        self.shared.world().closed = true;
        let _ = std::fs::remove_file(&self.path);
    }
}
/// The key of the model's link as its server keeps it.
fn key() -> links::Key {
    links::Key {
        fingerprint: [b'a'; 64],
        local: route().server_gid(),
        remote: route().client_gid(),
    }
}
/// The model's link, which is up in `registry`.
fn link(registry: &links::Registry) -> Arc<links::Handle> {
    registry.find(&key(), &LINK).expect("the model's link")
}
/// A second share's file: the wire file's bytes, each changed.
fn other() -> Arc<Vec<u8>> {
    Arc::new((0..4 * MIB).map(rewritten).collect())
}

/// A session that attaches to a link by its ID gets the link's next
/// channel number and the link's ID in its config, and Accepted, with no
/// queue pair of its own, no route exchange and no proof. Two sessions of
/// two shares then read at once on the one queue pair, each its own file
/// under its own handles, and neither sees a cell of the other.
#[test]
fn a_second_session_attaches_and_both_read_at_once() {
    let (file, second) = (file(), other());
    let (rig, device) = Rig::connect(1000.);
    let s = share("link-first", &file);
    let registry = registry(QUICK);
    let mut client = Scripted::new(device);
    thread::scope(|scope| {
        let server = rig.serve_in(scope, registry, &s, false, true);
        let _hangup = rig.hangup();
        let one = client.open(CHANNEL, &file);
        let link = link(registry);
        let mut attached = Attached::connect(scope, registry, "second", &second, b'a', |server| {
            attaching(server, LINK)
        });
        assert_eq!(attached.config(), (0, 4, LINK));
        let handle = attached.accepted();
        let two = client.open(4, &second);
        assert_eq!(client.numbers, [2, 4]);
        // The config named an RDMA lane's cells.
        let config = attached.shared.world().replies[0].clone();
        let word = |at: usize| u32::from_be_bytes(config[at..at + 4].try_into().unwrap());
        assert_eq!(word(116), protocol::TLShareTransportRDMA);
        assert_eq!((word(16), word(20)), (CELL as u32, RECEIVES as u32));
        // The first session's read stays open at its server, which has sent
        // every cell and waits for the closing ACK, while the second
        // session serves whole reads.
        let length = 6 * MIB + 17;
        client.hold(one, true);
        let a = client.read(one, s.handle, 5, length);
        assert_eq!(client.ends(one, a), Ok(length));
        for round in 0..3 {
            let b = client.read(two, handle, 9 + round, 2 * MIB);
            assert_eq!(client.ends(two, b), Ok(2 * MIB), "{round}");
        }
        client.hold(one, false);
        // Then reads of each in turn.
        for round in 1..4 {
            let b = client.read(two, handle, round * 4096, MIB + round);
            let a = client.read(one, s.handle, round * 70_000, 4096);
            assert_eq!(client.ends(two, b), Ok(MIB + round), "{round}");
            assert_eq!(client.ends(one, a), Ok(4096), "{round}");
        }
        // A handle is its own session's: the first share's handle names
        // nothing in the second session.
        let refused = client.read(two, s.writer + 1000, 0, 4096);
        assert_eq!(client.ends(two, refused), Err(libc::EBADF as u32));
        assert_eq!(link.retired(), None);
        // Each session ends alone, and the last one's end retires the link.
        attached.hangup();
        attached.join();
        assert_eq!(link.retired(), None);
        let again = client.read(one, s.handle, 0, MIB);
        assert_eq!(client.ends(one, again), Ok(MIB));
        // The client has every cell before its closing ACK leaves: the
        // first session's five reads are over once its server reports them.
        until("the reads' end at their server", || rig.served() == 5);
        rig.close();
        assert_eq!(server.join().unwrap(), -1);
        assert_eq!(link.retired(), Some(libc::ENOTCONN));
        assert!(registry.find(&key(), &LINK).is_none());
        assert_eq!(rig.wire.posted(SERVER), (0, 0));
    });
    client.close();
    assert_eq!(rig.failures(), [""; 0]);
}

/// The model's link with the session that made it, a second session that
/// attached to it, and the client's channel of each.
struct Two<'scope> {
    link: Arc<links::Handle>,
    first: ScopedJoinHandle<'scope, c_int>,
    second: Attached<'scope>,
    /// The second session's read handle of its share's file.
    handle: u64,
}
impl<'scope> Two<'scope> {
    fn start(
        scope: &'scope thread::Scope<'scope, '_>,
        rig: &Rig,
        registry: &'static links::Registry,
        share: &'scope Share,
        client: &mut Scripted,
        files: [&Arc<Vec<u8>>; 2],
        name: &str,
    ) -> Self {
        let first = rig.serve_in(scope, registry, share, false, true);
        assert_eq!(client.open(CHANNEL, files[0]), 0);
        let link = link(registry);
        let second = Attached::connect(scope, registry, name, files[1], b'a', |server| {
            attaching(server, LINK)
        });
        assert_eq!(second.config(), (0, 4, LINK));
        let handle = second.accepted();
        assert_eq!(client.open(4, files[1]), 1);
        Self {
            link,
            first,
            second,
            handle,
        }
    }
}

/// An attach finds its link under the fingerprint of its own TLS peer, the
/// two GIDs of its hello and the link's ID, all of them: with another
/// certificate, another GID at either end or another ID, the config's
/// status is ESTALE and names no channel and no link, and the connection
/// ends as a refused one does, with no session and no Accepted. A
/// fingerprint differs by its digits, not by their case. The link and its
/// session take no harm.
#[test]
fn an_attach_that_names_no_link_of_its_peer_is_stale() {
    let (file, second) = (file(), other());
    let (rig, device) = Rig::connect(1000.);
    let s = share("link-stale", &file);
    let registry = registry(QUICK);
    let mut client = Scripted::new(device);
    thread::scope(|scope| {
        let server = rig.serve_in(scope, registry, &s, false, true);
        let _hangup = rig.hangup();
        let one = client.open(CHANNEL, &file);
        let link = link(registry);
        type Case = (&'static str, u8, fn(&Server) -> Hello);
        let cases: [Case; 4] = [
            ("another certificate", b'b', |server| {
                attaching(server, LINK)
            }),
            ("another client GID", b'a', |server| {
                let mut hello = attaching(server, LINK);
                hello.0[96] = 9;
                hello
            }),
            ("another server GID", b'a', |server| {
                let mut hello = attaching(server, LINK);
                hello.0[112] = 9;
                hello
            }),
            ("another ID", b'a', |server| {
                let mut id = LINK;
                id[15] ^= 1;
                attaching(server, id)
            }),
        ];
        for (case, fingerprint, hello) in cases {
            let mut refused = Attached::connect(scope, registry, case, &second, fingerprint, hello);
            assert_eq!(
                refused.config(),
                (libc::ESTALE as u32, 0, [0; 16]),
                "{case}"
            );
            refused.join();
            let world = refused.shared.world();
            assert_eq!((world.replies.len(), world.finishes), (1, 1), "{case}");
            assert!(world.replies[0][156..204].iter().all(|b| *b == 0), "{case}");
        }
        // The same certificate, its fingerprint in the other case.
        let mut same = Attached::connect(scope, registry, "case", &second, b'A', |server| {
            attaching(server, LINK)
        });
        assert_eq!(same.config(), (0, 4, LINK));
        same.accepted();
        same.hangup();
        same.join();
        assert_eq!(link.retired(), None);
        let read = client.read(one, s.handle, 0, MIB);
        assert_eq!(client.ends(one, read), Ok(MIB));
        until("the read's end at its server", || rig.served() == 1);
        rig.close();
        assert_eq!(server.join().unwrap(), -1);
    });
    client.close();
    assert_eq!(rig.failures(), [""; 0]);
}

/// A session whose peer is revoked ends at the next request it takes idle,
/// and its channel with it: the request gets no cell, and the link drops
/// what still lands for the channel. A session whose client sends a cell
/// no open request expects ends the same way. Neither touches the link or
/// the other session, which goes on reading. Each fault comes once the
/// session's server has ended the read before it: a request that lands
/// while the server still serves a read is checked behind that read
/// (a_revoked_request_behind_a_read_is_refused).
#[test]
fn a_session_that_ends_takes_its_channel_alone() {
    for fault in ["revoked", "stray"] {
        let (file, second) = (file(), other());
        let (rig, device) = Rig::connect(1000.);
        let s = share(&format!("link-{fault}"), &file);
        let registry = registry(QUICK);
        let mut client = Scripted::new(device);
        thread::scope(|scope| {
            let files = [&file, &second];
            let mut two = Two::start(scope, &rig, registry, &s, &mut client, files, fault);
            let _hangup = rig.hangup();
            let read = client.read(1, two.handle, 0, MIB);
            assert_eq!(client.ends(1, read), Ok(MIB), "{fault}");
            // The client has every cell before its closing ACK leaves, so
            // the read may still be open at its server.
            until("the read's end at its server", || two.second.served() == 1);
            if fault == "revoked" {
                two.second.revoke();
                client.read(1, two.handle, 0, MIB);
            } else {
                client.stray(1);
            }
            // No test closed its TLS channel: the session ended itself.
            two.second.join();
            assert_eq!(client.done(1), [(read, Ok(MIB))], "{fault}");
            assert_eq!(two.second.served(), 1, "{fault}");
            assert_eq!(two.link.retired(), None, "{fault}");
            for round in 0..3 {
                let read = client.read(0, s.handle, round * 4096, 2 * MIB);
                assert_eq!(client.ends(0, read), Ok(2 * MIB), "{fault} {round}");
            }
            until("the reads' end at their server", || rig.served() == 3);
            rig.close();
            assert_eq!(two.first.join().unwrap(), -1);
            assert_eq!(two.link.retired(), Some(libc::ENOTCONN));
        });
        client.close();
        assert_eq!(rig.failures(), [""; 0]);
    }
}

/// A request that lands while its session's server still serves a read is
/// checked at once, behind that read. Once the peer is revoked it is
/// refused: it gets one FINAL with EACCES and no DATA cell, and the session
/// ends once the read before it is over, with its channel. The link and
/// the other session take no harm.
#[test]
fn a_revoked_request_behind_a_read_is_refused() {
    let (file, second) = (file(), other());
    let (rig, device) = Rig::connect(1000.);
    let s = share("link-revoked-behind", &file);
    let registry = registry(QUICK);
    let mut client = Scripted::new(device);
    thread::scope(|scope| {
        let files = [&file, &second];
        let mut two = Two::start(scope, &rig, registry, &s, &mut client, files, "behind");
        let _hangup = rig.hangup();
        // The read stays open at its server, which has sent every cell and
        // waits for the closing ACK.
        client.hold(1, true);
        let read = client.read(1, two.handle, 0, MIB);
        assert_eq!(client.ends(1, read), Ok(MIB));
        two.second.revoke();
        let refused = client.read(1, two.handle, 0, MIB);
        assert_eq!(client.ends(1, refused), Err(libc::EACCES as u32));
        assert_eq!(two.second.served(), 0);
        client.hold(1, false);
        // No test closed its TLS channel: the session ended itself.
        two.second.join();
        let done = [(read, Ok(MIB)), (refused, Err(libc::EACCES as u32))];
        assert_eq!(client.done(1), done);
        assert_eq!(two.second.served(), 1);
        assert_eq!(two.link.retired(), None);
        for round in 0..3 {
            let read = client.read(0, s.handle, round * 4096, 2 * MIB);
            assert_eq!(client.ends(0, read), Ok(2 * MIB), "{round}");
        }
        until("the reads' end at their server", || rig.served() == 3);
        rig.close();
        assert_eq!(two.first.join().unwrap(), -1);
        assert_eq!(two.link.retired(), Some(libc::ENOTCONN));
    });
    client.close();
    assert_eq!(rig.failures(), [""; 0]);
}

/// The session that brought the queue pair may end first: its channel is
/// detached, and the link stays up for the session that attached, whose
/// reads go on. The last session's end retires the link, and its queue
/// pair goes.
#[test]
fn a_link_outlives_the_session_that_made_it() {
    let (file, second) = (file(), other());
    let (rig, device) = Rig::connect(1000.);
    let s = share("link-outlives", &file);
    let registry = registry(QUICK);
    let mut client = Scripted::new(device);
    thread::scope(|scope| {
        let files = [&file, &second];
        let mut two = Two::start(scope, &rig, registry, &s, &mut client, files, "outlives");
        rig.close();
        until("the first session's detach", || rig.world(|w| w.left));
        assert_eq!(two.link.retired(), None);
        assert!(registry.find(&key(), &LINK).is_some());
        assert_eq!(rig.wire.posted(SERVER), (0, RECEIVES));
        for round in 0..3 {
            let read = client.read(1, two.handle, round * 70_000, MIB + 5);
            assert_eq!(client.ends(1, read), Ok(MIB + 5), "{round}");
        }
        until("the reads' end at their server", || {
            two.second.served() == 3
        });
        two.second.hangup();
        two.second.join();
        assert_eq!(two.first.join().unwrap(), -1);
        assert_eq!(two.link.retired(), Some(libc::ENOTCONN));
        assert!(registry.find(&key(), &LINK).is_none());
        assert_eq!(rig.wire.posted(SERVER), (0, 0));
    });
    client.close();
    assert_eq!(rig.failures(), [""; 0]);
}

/// A link that sleeps is woken by a doorbell on the TLS channel of any
/// session on it. A REQUEST sent with no doorbell waits in the link's
/// receive: the link's thread is asleep, and nothing else polls its queue
/// pair. A doorbell on the other session's channel wakes the link, and the
/// request is served. The sessions are past their keep-warm, through which
/// a session listens and holds its link polling.
#[test]
fn a_doorbell_on_either_session_wakes_the_sleeping_link() {
    let (file, second) = (file(), other());
    let (rig, device) = Rig::connect(1000.);
    let s = share("link-doorbell", &file);
    let registry = registry(ASLEEP);
    let mut client = Scripted::new(device);
    thread::scope(|scope| {
        let files = [&file, &second];
        let mut two = Two::start(scope, &rig, registry, &s, &mut client, files, "doorbell");
        let _hangup = rig.hangup();
        let worlds = [Arc::clone(&rig.shared), Arc::clone(&two.second.shared)];
        let handles = [s.handle, two.handle];
        // Each session's request, woken by the other session's doorbell,
        // then by its own.
        for (at, ringer) in [(0, 1), (1, 0), (0, 0), (1, 1)] {
            // Both sessions wait between requests, past their keep-warm,
            // where nothing wakes the link: the read before this one ended
            // at its closing ACK, and a session that sleeps on TLS no
            // longer listens. So the link's thread goes to sleep, and stays
            // asleep. A session's keep-warm ends on its clock, which moves
            // only here and as it sleeps on TLS: a session that served
            // nothing since sleeps on TLS still.
            for world in &worlds {
                let (checks, slices) = {
                    let world = world.world();
                    (world.quiet_checks, world.slices)
                };
                until("the session idle", || {
                    let world = world.world();
                    world.quiet_checks > checks || world.slices > slices
                });
                let slices = {
                    let mut world = world.world();
                    world.server_now += 2.;
                    world.slices
                };
                until("the session asleep on TLS", || {
                    world.world().slices > slices
                });
            }
            until("the link at rest", || two.link.rests());
            assert_eq!(rig.wire.posted(SERVER), (0, RECEIVES));
            let read = client.read(at, handles[at], 4096, MIB);
            until("the request in the link's receive", || {
                rig.wire.posted(SERVER).1 == RECEIVES - 1
            });
            assert!(two.link.rests(), "channel {at}");
            assert!(!client.done(at).iter().any(|&(id, _)| id == read));
            let rung = worlds[ringer].world().doorbells;
            worlds[ringer].world().tls.extend(doorbell());
            assert_eq!(client.ends(at, read), Ok(MIB), "channel {at}");
            assert_eq!(worlds[ringer].world().doorbells, rung + 1);
        }
        // The first session's last read ended before the second's last
        // one began: it slept on TLS between them.
        until("the reads' end at their server", || {
            two.second.served() == 2
        });
        two.second.hangup();
        two.second.join();
        rig.close();
        assert_eq!(two.first.join().unwrap(), -1);
    });
    client.close();
    assert_eq!(rig.failures(), [""; 0]);
}

/// A link carries 32 channels. The connection whose attach would open the
/// 33rd answers a config with EMFILE, no channel and no link, and ends as
/// a refused one does; the sessions on the link go on. Once a channel is
/// detached another attaches, under a number the link never drew.
#[test]
fn the_33rd_channel_of_a_link_is_refused() {
    let (file, second) = (file(), other());
    let (rig, device) = Rig::connect(1000.);
    let s = share("link-full", &file);
    let registry = registry(QUICK);
    let mut client = Scripted::new(device);
    thread::scope(|scope| {
        let server = rig.serve_in(scope, registry, &s, false, true);
        let _hangup = rig.hangup();
        let one = client.open(CHANNEL, &file);
        let link = link(registry);
        let mut places: Vec<_> = (1..crate::cells::lane::CHANNELS)
            .map(|_| connection::Place::open(Arc::clone(&link)).unwrap())
            .collect();
        let numbers: Vec<_> = places.iter().map(|place| place.number).collect();
        assert_eq!(numbers, (1..32).map(|n| 2 * n + 2).collect::<Vec<u32>>());
        let full = connection::Place::open(Arc::clone(&link)).err();
        assert_eq!(full, Some(libc::EMFILE));
        let mut refused = Attached::connect(scope, registry, "full", &second, b'a', |server| {
            attaching(server, LINK)
        });
        assert_eq!(refused.config(), (libc::EMFILE as u32, 0, [0; 16]));
        refused.join();
        let (replies, finishes) = {
            let world = refused.shared.world();
            (world.replies.len(), world.finishes)
        };
        assert_eq!((replies, finishes), (1, 1));
        let read = client.read(one, s.handle, 0, MIB);
        assert_eq!(client.ends(one, read), Ok(MIB));
        // One channel goes, and the next attach takes a new number.
        places.pop();
        let mut admitted = Attached::connect(scope, registry, "room", &second, b'a', |server| {
            attaching(server, LINK)
        });
        assert_eq!(admitted.config(), (0, 66, LINK));
        admitted.accepted();
        admitted.hangup();
        admitted.join();
        drop(places);
        assert_eq!(link.retired(), None);
        until("the read's end at its server", || rig.served() == 1);
        rig.close();
        assert_eq!(server.join().unwrap(), -1);
        assert_eq!(link.retired(), Some(libc::ENOTCONN));
    });
    client.close();
    assert_eq!(rig.failures(), [""; 0]);
}

/// A fault of the link ends every session on it: the link's fence, which
/// its link watch sets when the cable's peer goes, retires the link, each
/// session's loop ends as one whose lane failed, with its TLS channel
/// still open, and each connection detaches its channel. The queue pair
/// goes once the last has.
#[test]
fn a_link_fault_ends_every_session_on_it() {
    let (file, second) = (file(), other());
    let (rig, device) = Rig::connect(1000.);
    let s = share("link-fault", &file);
    let registry = registry(QUICK);
    let mut client = Scripted::new(device);
    thread::scope(|scope| {
        let files = [&file, &second];
        let mut two = Two::start(scope, &rig, registry, &s, &mut client, files, "fault");
        let _hangup = rig.hangup();
        for (at, handle) in [(0, s.handle), (1, two.handle)] {
            let read = client.read(at, handle, 0, MIB);
            assert_eq!(client.ends(at, read), Ok(MIB));
        }
        // The client has every cell before its closing ACK leaves, and a
        // fenced lane ends before it takes an ACK it was handed: each read
        // is over once its server reports it.
        until("the reads' end at their servers", || {
            rig.served() == 1 && two.second.served() == 1
        });
        rig.fence.set();
        two.second.join();
        until("the first session's detach", || rig.world(|w| w.left));
        assert_eq!(two.first.join().unwrap(), -1);
        assert_eq!(two.link.retired(), Some(libc::ENOTCONN));
        assert!(registry.find(&key(), &LINK).is_none());
        assert_eq!(rig.wire.posted(SERVER), (0, 0));
    });
    client.close();
    assert_eq!(rig.failures(), [""; 0]);
}

#[path = "link_hello_tests.rs"]
mod link_hello_tests;
