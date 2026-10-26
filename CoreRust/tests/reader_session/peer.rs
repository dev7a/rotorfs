//! The share server's side of a reader's control channel: the handshake for
//! authenticated TCP and for RDMA with its peer records and route proof, the
//! metadata requests the cases ask, and the checks a server can make of the
//! channel. Requests skip the doorbells an RDMA lane rings.
use crate::{
    big_endian::{put_u32, put_u64, u32_at},
    broker::{Server, Spy},
    core::{Options, Reader},
    hooks::{Queue, RESUME_QUEUE, Signal},
    verbs::ProofFault,
};
use errno::errno;
use rotorfs_core::protocol;
use std::{
    ffi::{CStr, CString, OsStr, c_char, c_int},
    fs,
    io::{Read, Write},
    net::Shutdown,
    os::{
        fd::{AsRawFd, IntoRawFd, RawFd},
        unix::{ffi::OsStrExt, net::UnixStream},
    },
    path::{Path, PathBuf},
    ptr,
    sync::{Arc, Mutex, mpsc},
    thread,
    time::{Duration, Instant},
};

pub(crate) const TCP_WRITE: u64 =
    protocol::TLShareFlagReadWrite as u64 | protocol::TLShareFlagBulkTCP as u64;
pub(crate) const EPOCH_STEP: u64 = 1 << 48;

/// The handshake's answer: the share `Test` of `trust` and `share`, with
/// status, transport and write grant.
pub(crate) fn config(
    trust: [u8; 16],
    share: [u8; 16],
    status: u32,
    tcp: bool,
    writable: bool,
) -> Vec<u8> {
    let mut wire = vec![0; size_of::<protocol::TLShareConfigWire>()];
    put_u32(&mut wire, 0, protocol::TLShareConfigMagic as u32);
    put_u32(&mut wire, 4, protocol::TLShareProtocolVersion as u32);
    put_u32(&mut wire, 8, status);
    let granted = if status == 0 && writable {
        protocol::TLShareFlagReadWrite
    } else {
        0
    };
    put_u32(&mut wire, 12, granted as u32);
    put_u32(&mut wire, 16, protocol::TLShareSlotBytes as u32);
    put_u32(&mut wire, 20, protocol::TLShareDepth as u32);
    put_u32(&mut wire, 24, protocol::TLShareMaximumRetries as u32);
    put_u32(&mut wire, 28, protocol::TLShareAckEveryBatches as u32);
    put_u32(&mut wire, 32, 4);
    wire[52..56].copy_from_slice(b"Test");
    put_u32(
        &mut wire,
        116,
        if tcp {
            protocol::TLShareTransportTCP
        } else {
            protocol::TLShareTransportRDMA
        },
    );
    wire[124..140].copy_from_slice(&share);
    wire[140..156].copy_from_slice(&trust);
    if status == 0 {
        wire[156..172].fill(0x41);
        wire[172..204].fill(0x42);
    }
    wire
}
/// Reads a hello and checks it asks for `flags` of `trust` and `share`, as a
/// first session on its route: no parent session and, for TCP, no GIDs.
pub(crate) fn expect_hello(
    peer: &mut UnixStream,
    flags: u64,
    trust: [u8; 16],
    share: [u8; 16],
) -> Vec<u8> {
    let mut hello = vec![0; size_of::<protocol::TLShareHelloWire>()];
    peer.read_exact(&mut hello).unwrap();
    assert_eq!(u32_at(&hello, 0) as u64, protocol::TLShareHelloMagic as u64);
    assert_eq!(
        u32_at(&hello, 4) as u64,
        protocol::TLShareProtocolVersion as u64
    );
    assert_eq!(u32_at(&hello, 8) as u64, flags);
    assert_eq!(hello[16..32], share);
    assert_eq!(hello[32..48], trust);
    assert!(hello[48..96].iter().all(|b| *b == 0));
    if flags & protocol::TLShareFlagBulkTCP as u64 != 0 {
        assert!(hello[96..128].iter().all(|b| *b == 0));
    }
    hello
}
/// The next request that is not a doorbell, with its paths, or None at end
/// of file.
pub(crate) fn next_request(peer: &mut UnixStream) -> Option<(Vec<u8>, Vec<u8>)> {
    loop {
        let mut request = vec![0; size_of::<protocol::TLShareRequestWire>()];
        peer.read_exact(&mut request).ok()?;
        assert_eq!(
            u32_at(&request, 0) as u64,
            protocol::TLShareRequestMagic as u64
        );
        assert_eq!(
            u32_at(&request, 4) as u64,
            protocol::TLShareProtocolVersion as u64
        );
        if u32_at(&request, 8) == protocol::TLShareOperationDoorbell {
            continue;
        }
        let length = u32_at(&request, 60) as usize + u32_at(&request, 64) as usize;
        let mut paths = vec![0; length];
        peer.read_exact(&mut paths).unwrap();
        return Some((request, paths));
    }
}
pub(crate) fn expect_request(peer: &mut UnixStream, operation: u64) -> Vec<u8> {
    let (request, _) = next_request(peer).expect("a request");
    assert_eq!(u32_at(&request, 8) as u64, operation);
    request
}
/// The success response to `request`, at generation 2.
pub(crate) fn response(request: &[u8]) -> Vec<u8> {
    let mut wire = vec![0; size_of::<protocol::TLShareResponseWire>()];
    put_u32(&mut wire, 0, protocol::TLShareResponseMagic as u32);
    put_u32(&mut wire, 4, protocol::TLShareProtocolVersion as u32);
    wire[16..24].copy_from_slice(&request[16..24]);
    put_u64(&mut wire, 32, 2);
    wire
}
fn peek(peer: RawFd, bytes: &mut [u8]) -> isize {
    // SAFETY: an exclusive buffer; a peek that never waits.
    unsafe {
        libc::recv(
            peer,
            bytes.as_mut_ptr().cast(),
            bytes.len(),
            libc::MSG_PEEK | libc::MSG_DONTWAIT,
        )
    }
}
/// Waits up to two seconds for the reader to close its end, consuming the
/// doorbells it rang before.
pub(crate) fn assert_peer_closed(peer: &UnixStream) {
    let deadline = Instant::now() + Duration::from_secs(2);
    let mut request = vec![0u8; size_of::<protocol::TLShareRequestWire>()];
    loop {
        let count = peek(peer.as_raw_fd(), &mut request);
        if count == 0 {
            return;
        }
        if count == request.len() as isize
            && u32_at(&request, 8) == protocol::TLShareOperationDoorbell
        {
            (&*peer).read_exact(&mut request).unwrap();
            continue;
        }
        assert!(
            count < 0 && errno().0 == libc::EAGAIN || count > 0 && (count as usize) < request.len(),
            "nothing but doorbells and the end follow"
        );
        assert!(
            Instant::now() < deadline,
            "the reader's end of the channel closed"
        );
        thread::sleep(Duration::from_millis(20));
    }
}
/// The reader's end is open and sent nothing.
pub(crate) fn assert_peer_open(peer: RawFd) {
    let count = peek(peer, &mut [0u8; 1]);
    assert!(
        count < 0 && errno().0 == libc::EAGAIN,
        "the channel is open"
    );
}
/// Waits up to `seconds` for `condition`.
pub(crate) fn eventually(seconds: f64, condition: impl Fn() -> bool) -> bool {
    let deadline = Instant::now() + Duration::from_secs_f64(seconds);
    while !condition() {
        if Instant::now() >= deadline {
            return false;
        }
        thread::sleep(Duration::from_millis(2));
    }
    true
}

/// A reader on a live TCP session, and the server's end of its control
/// channel.
pub(crate) fn tcp_session(options: Options) -> (Reader, UnixStream) {
    let (client, mut peer) = UnixStream::pair().unwrap();
    peer.write_all(&config(
        options.trust,
        options.share,
        0,
        true,
        options.write,
    ))
    .unwrap();
    let reader = Reader::connect(options, client.into_raw_fd()).expect("the reader connects");
    let flags = protocol::TLShareFlagBulkTCP
        | if options.write {
            protocol::TLShareFlagReadWrite
        } else {
            0
        };
    expect_hello(&mut peer, flags as u64, options.trust, options.share);
    assert_eq!(reader.device_name(), b"authenticated_tcp");
    (reader, peer)
}
/// A share server for a resumed credential: answers the hello with `config`
/// after checking it asks for `flags`, then hands its end to `served`.
pub(crate) fn resumed_server(
    flags: u64,
    trust: [u8; 16],
    share: [u8; 16],
    config: Vec<u8>,
    served: mpsc::Sender<UnixStream>,
) -> Server {
    Box::new(move |mut peer: UnixStream| {
        peer.write_all(&config).unwrap();
        expect_hello(&mut peer, flags, trust, share);
        // The case may have stopped listening.
        let _ = served.send(peer);
    })
}
/// Holds `queue` until the returned signal is given: returns once the
/// queue runs the holding item, so nothing queued after it runs before the
/// signal.
pub(crate) fn hold_queue(queue: &Queue) -> Arc<Signal> {
    let (held, release) = (Arc::new(Signal::new()), Arc::new(Signal::new()));
    {
        let (held, release) = (Arc::clone(&held), Arc::clone(&release));
        queue.submit(move || {
            held.signal();
            assert!(release.wait(5.0), "the case released the queue");
        });
    }
    assert!(held.wait(2.0), "the queue is held");
    release
}
/// Fails `reader`'s idle session terminally: a byte the server never owed
/// arrives, which its control watch finds, reports and cleans up after. The
/// reader's resume queue is held until the case has seen the failure, so the
/// poll the failure schedules cannot rebind the session first.
pub(crate) fn fail_terminally(reader: &Reader, peer: &mut UnixStream, spy: &Spy) {
    let reports = spy.terminal();
    let resume = hold_queue(&reader.queue(RESUME_QUEUE));
    peer.write_all(&[0x7f]).unwrap();
    assert!(eventually(2.0, || spy.terminal() > reports));
    assert!(reader.failed());
    resume.signal();
}
/// Three of the fast poll's beats, then a fence of the resume queue: a poll
/// that was already scheduled has fired and finished, and a loop still
/// running has asked again.
pub(crate) fn await_resume_beats(queue: &Queue) {
    thread::sleep(Duration::from_millis(60));
    queue.fence();
}

// MARK: RDMA

/// The GIDs of read lane `index`'s route: the client's 0x11 and the
/// server's 0x22, each counted up by the index. Lane 0 is the test route.
pub(crate) fn lane_gids(index: u8) -> ([u8; 16], [u8; 16]) {
    ([0x11 + index; 16], [0x22 + index; 16])
}
/// One route proof record: `role` between `client` and `server` with `nonce`.
fn proof(role: u64, nonce: &[u8; 32], client: &[u8; 16], server: &[u8; 16]) -> Vec<u8> {
    let mut wire = vec![0u8; 80];
    put_u32(&mut wire, 0, protocol::TLShareRDMAProofMagic as u32);
    put_u32(&mut wire, 4, protocol::TLShareRDMAProofVersion as u32);
    put_u32(&mut wire, 8, role as u32);
    wire[16..48].copy_from_slice(nonce);
    wire[48..64].copy_from_slice(client);
    wire[64..80].copy_from_slice(server);
    wire
}
/// What an RDMA lane's server expects and answers: the lane's index among
/// `count` lanes (a count of 1 is an unstriped primary), its access, the
/// status it answers with and the proof fault it plays.
#[derive(Clone, Copy)]
pub(crate) struct Lane {
    pub(crate) index: u8,
    pub(crate) count: u8,
    pub(crate) writable: bool,
    pub(crate) status: u32,
    pub(crate) fault: ProofFault,
}
impl Lane {
    pub(crate) const PRIMARY: Self = Self {
        index: 0,
        count: 1,
        writable: true,
        status: 0,
        fault: ProofFault::None,
    };
}
/// Waits for the end the client leaves: it sends nothing more.
pub(crate) fn wait_for_end(peer: &mut UnixStream) {
    let mut byte = [0u8; 1];
    assert_eq!(
        peer.read(&mut byte).unwrap(),
        0,
        "the client sends nothing more"
    );
}
/// The server's side of an RDMA lane's handshake on the lane's route: the
/// hello, which a lane beyond the first sends with its primary's session,
/// and its answer; then the queue pairs' peer records and the route proof's
/// challenge, confirmation and acceptance. A refusal stops after its
/// answer. A proof fault plays its part of the exchange (a wrong peer
/// record, challenge or acceptance), then waits for the client to close
/// where the client stops: before its local peer record when its device
/// carries another GID, before the confirmation when the challenge or the
/// proof's transfer fails. ClosedControl returns after its challenge, and
/// the caller lets the channel go. `gate` signals once the hello is in and
/// waits before the answer.
pub(crate) fn serve_lane(
    peer: &mut UnixStream,
    trust: [u8; 16],
    share: [u8; 16],
    lane: Lane,
    gate: Option<(&Signal, &Signal)>,
) {
    let (client, server) = lane_gids(lane.index);
    let mut hello = vec![0; size_of::<protocol::TLShareHelloWire>()];
    peer.read_exact(&mut hello).unwrap();
    let striped = lane.count > 1;
    let flags = if lane.writable {
        protocol::TLShareFlagReadWrite
    } else {
        0
    } | if striped {
        protocol::TLShareFlagStripedRead
    } else {
        0
    };
    assert_eq!(u32_at(&hello, 0) as u64, protocol::TLShareHelloMagic as u64);
    assert_eq!(u32_at(&hello, 8) as u64, flags as u64);
    let reserved = if striped {
        (u32::from(lane.count) << 16) | u32::from(lane.index)
    } else {
        0
    };
    assert_eq!(u32_at(&hello, 12), reserved);
    assert_eq!(hello[16..32], share);
    assert_eq!(hello[32..48], trust);
    let parent = lane.index > 0;
    assert!(
        hello[48..64]
            .iter()
            .all(|b| *b == if parent { 0x41 } else { 0 })
    );
    assert!(
        hello[64..96]
            .iter()
            .all(|b| *b == if parent { 0x42 } else { 0 })
    );
    assert_eq!(hello[96..112], client);
    assert_eq!(hello[112..128], server);
    if let Some((reached, release)) = gate {
        reached.signal();
        assert!(release.wait(5.0), "the case released the lane's server");
    }
    peer.write_all(&config(trust, share, lane.status, false, lane.writable))
        .unwrap();
    if lane.status != 0 {
        return;
    }
    if lane.fault == ProofFault::WrongLocalGid {
        // The client's device carries another GID: it never selects one.
        return wait_for_end(peer);
    }
    let mut local = [0u8; size_of::<protocol::TLSharePeerWire>()];
    peer.read_exact(&mut local).unwrap();
    assert_eq!(u32_at(&local, 0) as u64, protocol::TLSharePeerMagic as u64);
    assert_eq!(
        u32_at(&local, 4) as u64,
        protocol::TLShareProtocolVersion as u64
    );
    assert_eq!(u16::from_be_bytes([local[10], local[11]]), 1);
    assert_eq!(local[20..36], client);
    let mut remote = [0u8; size_of::<protocol::TLSharePeerWire>()];
    put_u32(&mut remote, 0, protocol::TLSharePeerMagic as u32);
    put_u32(&mut remote, 4, protocol::TLShareProtocolVersion as u32);
    remote[8..10].copy_from_slice(&1u16.to_be_bytes());
    remote[10..12].copy_from_slice(&1u16.to_be_bytes());
    put_u32(&mut remote, 12, 9);
    put_u32(&mut remote, 16, 5);
    remote[20..36].copy_from_slice(&server);
    match lane.fault {
        ProofFault::WrongPeerGid => remote[20] ^= 1,
        ProofFault::WrongPeerGidIndex => remote[10..12].copy_from_slice(&2u16.to_be_bytes()),
        _ => {}
    }
    peer.write_all(&remote).unwrap();
    if matches!(
        lane.fault,
        ProofFault::NoChallenge | ProofFault::WrongPeerGid | ProofFault::WrongPeerGidIndex
    ) {
        return wait_for_end(peer);
    }
    let mut nonce = [0x63; 32];
    let mut challenge = proof(
        protocol::TLShareRDMAProofChallenge as u64,
        &nonce,
        &client,
        &server,
    );
    match lane.fault {
        ProofFault::WrongChallengeGid => challenge[48] ^= 1,
        ProofFault::ZeroChallengeNonce => {
            nonce = [0; 32];
            challenge[16..48].copy_from_slice(&nonce);
        }
        _ => {}
    }
    peer.write_all(&challenge).unwrap();
    match lane.fault {
        // The server's side ends after its challenge: the caller lets the
        // channel go.
        ProofFault::ClosedControl => return,
        ProofFault::None | ProofFault::WrongAcceptedNonce => {}
        // The client refuses the challenge or fails the proof's transfer
        // on its queue pair, and confirms nothing.
        _ => return wait_for_end(peer),
    }
    let mut confirmed = vec![0u8; 80];
    peer.read_exact(&mut confirmed).unwrap();
    assert_eq!(
        confirmed,
        proof(
            protocol::TLShareRDMAProofConfirm as u64,
            &nonce,
            &client,
            &server
        )
    );
    let mut accepted = proof(
        protocol::TLShareRDMAProofAccepted as u64,
        &nonce,
        &client,
        &server,
    );
    if lane.fault == ProofFault::WrongAcceptedNonce {
        accepted[16] ^= 1;
    }
    peer.write_all(&accepted).unwrap();
    if lane.fault == ProofFault::WrongAcceptedNonce {
        wait_for_end(peer);
    }
}
/// The server's side of an RDMA primary's handshake on the test route.
pub(crate) fn serve_rdma(peer: &mut UnixStream, options: Options, fault: ProofFault) {
    let lane = Lane {
        writable: options.write,
        fault,
        ..Lane::PRIMARY
    };
    serve_lane(peer, options.trust, options.share, lane, None);
}
/// The server's side of a metadata sibling's handshake: authenticated TCP
/// for metadata alone, under its primary's session, answered with `status`.
pub(crate) fn serve_metadata(
    peer: &mut UnixStream,
    trust: [u8; 16],
    share: [u8; 16],
    writable: bool,
    status: u32,
) {
    let access = if writable {
        protocol::TLShareFlagReadWrite
    } else {
        0
    };
    let mut hello = vec![0; size_of::<protocol::TLShareHelloWire>()];
    peer.read_exact(&mut hello).unwrap();
    let mut expected = vec![0; size_of::<protocol::TLShareHelloWire>()];
    put_u32(&mut expected, 0, protocol::TLShareHelloMagic as u32);
    put_u32(&mut expected, 4, protocol::TLShareProtocolVersion as u32);
    put_u32(
        &mut expected,
        8,
        (protocol::TLShareFlagMetadataOnly | protocol::TLShareFlagBulkTCP | access) as u32,
    );
    expected[16..32].copy_from_slice(&share);
    expected[32..48].copy_from_slice(&trust);
    expected[48..64].fill(0x41);
    expected[64..96].fill(0x42);
    // The whole record: reserved words and GIDs zero, the parent's session.
    assert_eq!(hello, expected);
    let mut answer = config(trust, share, status, true, writable);
    if status == 0 {
        put_u32(
            &mut answer,
            12,
            (protocol::TLShareFlagMetadataOnly | access) as u32,
        );
    }
    peer.write_all(&answer).unwrap();
}
/// The case directories `scratch` made that their cases have not removed,
/// which a failing case's panic removes before the process aborts.
static SCRATCH: Mutex<Vec<PathBuf>> = Mutex::new(Vec::new());
/// A fresh directory for a case's files, and the path of the performance
/// page `name` in it. The case removes it with `remove_scratch`.
pub(crate) fn scratch(name: &str) -> (PathBuf, CString) {
    let mut template = b"/private/tmp/rotorfs-reader-case.XXXXXX\0".to_vec();
    // SAFETY: a writable terminated template.
    assert!(!unsafe { libc::mkdtemp(template.as_mut_ptr().cast()) }.is_null());
    template.pop();
    let directory = PathBuf::from(OsStr::from_bytes(&template));
    SCRATCH.lock().unwrap().push(directory.clone());
    let page = CString::new(directory.join(name).as_os_str().as_bytes()).unwrap();
    (directory, page)
}
/// Removes a directory `scratch` made.
pub(crate) fn remove_scratch(directory: &Path) {
    SCRATCH.lock().unwrap().retain(|made| made != directory);
    fs::remove_dir_all(directory).unwrap();
}
/// Removes, as far as it can, every case directory still there; for a
/// panic, so it never waits for the list.
pub(crate) fn remove_remaining_scratch() {
    if let Ok(directories) = SCRATCH.try_lock() {
        for directory in directories.iter() {
            let _ = fs::remove_dir_all(directory);
        }
    }
}
/// The page a reader counts into, as the Agent reads it, or None when no
/// valid page is at `path`.
pub(crate) fn page(path: &CStr) -> Option<([u8; 16], u64, u64)> {
    #[repr(C)]
    struct TelemetryReader {
        descriptor: c_int,
        page: *const u8,
    }
    const _: () = assert!(size_of::<TelemetryReader>() == 16);
    unsafe extern "C" {
        fn RotorFSTelemetryReaderOpen(path: *const c_char, reader: *mut TelemetryReader) -> c_int;
        fn RotorFSTelemetryReaderRead(
            reader: *const TelemetryReader,
            session: *mut u8,
            read: *mut u64,
            written: *mut u64,
        ) -> c_int;
        fn RotorFSTelemetryReaderClose(reader: *mut TelemetryReader);
    }
    let mut reader = TelemetryReader {
        descriptor: -1,
        page: ptr::null(),
    };
    let (mut session, mut read, mut written) = ([0u8; 16], 0, 0);
    // SAFETY: a terminated path and an exclusive reader, closed below.
    unsafe {
        if RotorFSTelemetryReaderOpen(path.as_ptr(), &mut reader) != 0 {
            return None;
        }
        let status =
            RotorFSTelemetryReaderRead(&reader, session.as_mut_ptr(), &mut read, &mut written);
        RotorFSTelemetryReaderClose(&mut reader);
        (status == 0).then_some((session, read, written))
    }
}
/// A file a control server answers opens of: its path, handle and size.
#[derive(Clone)]
pub(crate) struct File {
    pub(crate) path: &'static [u8],
    pub(crate) handle: u64,
    pub(crate) size: u64,
}
/// A share server that answers a reader's control requests on its own
/// thread: opens and closes of its files, a lookup of the share's root and
/// StatFS, past every doorbell. Any other request is a failure.
pub(crate) struct Control {
    stream: UnixStream,
    closed: Arc<Signal>,
}
impl Control {
    pub(crate) fn serve(peer: UnixStream, files: Vec<File>) -> Self {
        Self::serving(peer, Some(files))
    }
    /// A read lane's control server, which takes doorbells alone.
    pub(crate) fn doorbells(peer: UnixStream) -> Self {
        Self::serving(peer, None)
    }
    fn serving(peer: UnixStream, files: Option<Vec<File>>) -> Self {
        let closed = Arc::new(Signal::new());
        let stream = peer.try_clone().unwrap();
        {
            let closed = Arc::clone(&closed);
            thread::spawn(move || {
                let mut peer = peer;
                while let Some((request, paths)) = next_request(&mut peer) {
                    let files = files
                        .as_ref()
                        .expect("a lane's control carries no requests");
                    let mut answer = response(&request);
                    match u32_at(&request, 8) {
                        protocol::TLShareOperationOpen => {
                            let file = files
                                .iter()
                                .find(|file| file.path == &paths[..])
                                .expect("a served file");
                            put_u64(&mut answer, 24, file.handle);
                            put_u32(&mut answer, 12, protocol::TLShareItemTypeFile as u32);
                            put_u64(&mut answer, 48, file.size);
                        }
                        protocol::TLShareOperationClose => {}
                        protocol::TLShareOperationLookup if paths.is_empty() => {
                            put_u32(&mut answer, 12, protocol::TLShareItemTypeDirectory as u32);
                            put_u64(&mut answer, 64, 1);
                        }
                        protocol::TLShareOperationStatFS => {
                            put_u32(&mut answer, 80, protocol::TLShareCaseSensitive as u32);
                            put_u64(&mut answer, 56, 4096);
                        }
                        operation => panic!("an unexpected control request {operation}"),
                    }
                    if peer.write_all(&answer).is_err() {
                        break;
                    }
                }
                closed.signal();
            });
        }
        Self { stream, closed }
    }
    /// Writes a byte the reader never asked for.
    pub(crate) fn unsolicited(&self) {
        (&self.stream).write_all(&[0x7f]).unwrap();
    }
    pub(crate) fn shutdown(&self) {
        self.stream.shutdown(Shutdown::Both).unwrap();
    }
    /// A descriptor of the server's end, for an observer.
    pub(crate) fn descriptor(&self) -> RawFd {
        self.stream.as_raw_fd()
    }
    /// Whether the server's thread has read the reader's end of the channel,
    /// past every doorbell before it; assert_closed still finds it.
    pub(crate) fn reached_end(&self) -> bool {
        self.closed.pending() > 0
    }
    /// Waits up to two seconds for the reader to close its end.
    pub(crate) fn assert_closed(&self) {
        assert!(
            self.closed.wait(2.0),
            "the reader's end of the channel closed"
        );
    }
}
/// An RDMA primary over the test route, its control channel served by a
/// control server that answers for `files`, whose queue pair serves them.
pub(crate) fn rdma_session(options: Options, files: Vec<File>) -> (Reader, Control) {
    rdma_session_with(options, files, None)
}
/// An RDMA primary as rdma_session makes one, which keeps its performance
/// page at `telemetry`.
pub(crate) fn rdma_session_with(
    options: Options,
    files: Vec<File>,
    telemetry: Option<&CStr>,
) -> (Reader, Control) {
    let (client, mut peer) = UnixStream::pair().unwrap();
    let server = thread::spawn(move || {
        serve_rdma(&mut peer, options, ProofFault::None);
        peer
    });
    let reader = Reader::connect_with(options, client.into_raw_fd(), telemetry)
        .expect("the reader connects");
    let peer = server.join().unwrap();
    assert_eq!(reader.device_name(), b"rdma_test");
    reader.endpoint().serve_files(&files, 1, 0);
    (reader, Control::serve(peer, files))
}
