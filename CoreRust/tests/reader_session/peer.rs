//! The share server's side of a reader's control channel: the handshake for
//! authenticated TCP, for an RDMA lane, which attaches to the Agent's link,
//! and for a metadata sibling; the metadata requests the cases ask; and the
//! checks a server can make of the channel. Requests skip the doorbells an
//! RDMA lane rings. For the Agent's link it is the server's side of the link
//! hello, with the queue pairs' peer records and the route proof.
//!
//! The RDMA fixtures are here too, in which this binary is both of a lane's
//! other parties (agent.rs, verbs.rs). `attach` is the Agent's attach of a
//! lane's folder, with the link hello this module answers. `admit` is the
//! server's answer to the lane's attaching hello. `rdma_session` makes a
//! primary whose lane attached that way, with its control channel through
//! the Agent's relay, and `settle`, `released` and `Session::finish` wait
//! for what the Agent does on its own threads: the READs' closing ACKs, and
//! the folder's and the link's end.
use crate::{
    agent::{Folder, Peer, Route},
    big_endian::{put_u32, put_u64, u32_at},
    broker::{Server, Spy},
    core::{Options, Reader},
    hooks::{
        HORIZON, POLL_PACE, Queue, RESUME_QUEUE, STREAM_QUEUE, Signal, advance_raw_clock, polls,
    },
    tcp::pattern,
    verbs::{self, Endpoint},
};
use errno::errno;
use rotorfs_core::protocol;
use std::{
    ffi::{CStr, CString, OsStr, c_char, c_int},
    fs,
    io::{Read, Write},
    net::Shutdown,
    os::{
        fd::{AsRawFd, FromRawFd, IntoRawFd, OwnedFd, RawFd},
        unix::{ffi::OsStrExt, net::UnixStream},
    },
    path::{Path, PathBuf},
    ptr,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

pub(crate) const TCP_WRITE: u64 =
    protocol::TLShareFlagReadWrite as u64 | protocol::TLShareFlagBulkTCP as u64;
pub(crate) const EPOCH_STEP: u64 = 1 << 48;
/// The first channel a share server opens on a link this binary's Agent
/// made: the server's GID is the higher of the route's two, so its end
/// draws the even numbers.
pub(crate) const FIRST: u32 = 2;

/// The handshake's answer: the share `Test` of `trust` and `share`, with
/// status, transport and write grant. An RDMA lane's answer names the cell's
/// length and the receives each end keeps posted, and its caller adds the
/// channel and the link (serve_attach); a TCP session's names the frames
/// TCP carries.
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
    let (slot, depth) = if tcp {
        (protocol::TLShareSlotBytes, protocol::TLShareDepth)
    } else {
        (
            protocol::TLShareCellBytes,
            protocol::TLShareCellReceiveDepth,
        )
    };
    put_u32(&mut wire, 16, slot as u32);
    put_u32(&mut wire, 20, depth as u32);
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
/// first session on its route: no parent session, no link and, for TCP, no
/// GIDs.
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
    assert_eq!(hello.len(), 144);
    assert!(hello[128..144].iter().all(|b| *b == 0));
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
/// Reads what `peer` holds into `bytes`, without waiting.
fn take(peer: RawFd, bytes: &mut [u8]) -> isize {
    // SAFETY: an exclusive buffer; a read that never waits.
    unsafe {
        libc::recv(
            peer,
            bytes.as_mut_ptr().cast(),
            bytes.len(),
            libc::MSG_DONTWAIT,
        )
    }
}
/// Waits in kevent(2), until `deadline`, for `peer` to hold `length` bytes
/// or its other end to close: false when neither came.
fn await_bytes(peer: RawFd, length: usize, deadline: Instant) -> bool {
    // SAFETY: a new kqueue, which the owned descriptor closes.
    let queue = unsafe { libc::kqueue() };
    assert!(queue >= 0, "a kqueue: {}", errno());
    // SAFETY: the descriptor kqueue just returned, owned from here.
    let queue = unsafe { OwnedFd::from_raw_fd(queue) };
    let change = libc::kevent {
        ident: peer as usize,
        filter: libc::EVFILT_READ,
        flags: libc::EV_ADD,
        fflags: libc::NOTE_LOWAT,
        data: length as isize,
        udata: ptr::null_mut(),
    };
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        let timeout = libc::timespec {
            tv_sec: left.as_secs() as libc::time_t,
            tv_nsec: left.subsec_nanos() as libc::c_long,
        };
        // SAFETY: an all-zero record is a kevent to fill.
        let mut event: libc::kevent = unsafe { std::mem::zeroed() };
        // SAFETY: one change and room for one event, which live through
        // the call.
        let count = unsafe { libc::kevent(queue.as_raw_fd(), &change, 1, &mut event, 1, &timeout) };
        match count {
            0 => return false,
            1 => return true,
            _ if errno().0 == libc::EINTR => {}
            _ => panic!("kevent: {}", errno()),
        }
    }
}
/// Waits, up to HORIZON in all, for the reader to close its end, taking the
/// doorbells it rang before. Each wait ends when a whole request or the end
/// is there. A server thread that reads the same channel may take what
/// ended a wait first; the reader rings with one send, and each side reads
/// a whole request at a time, so neither takes part of a doorbell.
pub(crate) fn assert_peer_closed(peer: &UnixStream) {
    let deadline = Instant::now() + HORIZON;
    let mut request = vec![0u8; size_of::<protocol::TLShareRequestWire>()];
    loop {
        assert!(
            await_bytes(peer.as_raw_fd(), request.len(), deadline),
            "the reader's end of the channel closed within {HORIZON:?}"
        );
        let count = take(peer.as_raw_fd(), &mut request);
        if count == 0 {
            return;
        }
        if count < 0 && errno().0 == libc::EAGAIN {
            // A server thread took it.
            continue;
        }
        assert!(
            count == request.len() as isize
                && u32_at(&request, 8) == protocol::TLShareOperationDoorbell,
            "nothing but doorbells and the end follow"
        );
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
/// Waits, up to HORIZON, for `condition`; false when it never held.
pub(crate) fn eventually(condition: impl Fn() -> bool) -> bool {
    let deadline = Instant::now() + HORIZON;
    while !condition() {
        if Instant::now() >= deadline {
            return false;
        }
        thread::sleep(Duration::from_millis(2));
    }
    true
}
/// What `receiver` gets next, which must come within HORIZON.
#[track_caller]
pub(crate) fn received<T>(receiver: &mpsc::Receiver<T>) -> T {
    match receiver.recv_timeout(HORIZON) {
        Ok(value) => value,
        Err(error) => panic!("nothing was received within {HORIZON:?}: {error}"),
    }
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
            assert!(release.wait(), "the case released the queue");
        });
    }
    assert!(held.wait(), "the queue is held");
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
    assert!(eventually(|| spy.terminal() > reports));
    assert!(reader.failed());
    resume.signal();
}
/// Waits until every resume poll `queue` has scheduled has run to its end,
/// and checks that none of them scheduled another: the poll has stopped. A
/// poll that asks again schedules its next before it ends, so the counts
/// agree only once no poll is left.
pub(crate) fn await_resume_beats(queue: &Queue) {
    queue.fence();
    let (scheduled, _) = polls(queue);
    assert!(
        eventually(|| {
            let (now, finished) = polls(queue);
            now != scheduled || finished == now
        }),
        "every resume poll scheduled ran to its end"
    );
    assert_eq!(
        polls(queue).0,
        scheduled,
        "no resume poll was scheduled again"
    );
}
/// A millisecond past how long a failed session over more than one link
/// waits to learn whether one of its links went down, in nanoseconds.
pub(crate) const PAST_LANE_LOSS_SETTLE: u64 =
    (rotorfs_core::RotorFSLaneLossSettleMilliseconds as u64 + 1) * 1_000_000;
/// Moves the held raw clock on by `nanoseconds` while no resume poll of
/// `queue` runs, and clears the poll's pace: the next pace a poll records
/// is that of one that read the clock after the move.
pub(crate) fn advance_between_polls(queue: &Queue, nanoseconds: u64) {
    let resume = hold_queue(queue);
    advance_raw_clock(nanoseconds);
    POLL_PACE.store(0, Ordering::SeqCst);
    resume.signal();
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
/// status it answers with, and whether it is a write lane, the one beside
/// read lane `index` of `count`.
#[derive(Clone, Copy)]
pub(crate) struct Lane {
    pub(crate) index: u8,
    pub(crate) count: u8,
    pub(crate) writable: bool,
    pub(crate) status: u32,
    pub(crate) write_lane: bool,
}
impl Lane {
    pub(crate) const PRIMARY: Self = Self {
        index: 0,
        count: 1,
        writable: true,
        status: 0,
        write_lane: false,
    };
    /// Lane `index` of `count`, granted.
    pub(crate) fn of(index: u8, count: u8, writable: bool) -> Self {
        Self {
            index,
            count,
            writable,
            status: 0,
            write_lane: false,
        }
    }
    /// The write lane beside read lane `index` of `count`, granted.
    pub(crate) fn writer(index: u8, count: u8) -> Self {
        Self {
            write_lane: true,
            ..Self::of(index, count, true)
        }
    }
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
/// The server's side of the route exchange and the proof of a link's queue
/// pair between `client` and `server`, which follow a link hello's config:
/// the queue pairs' peer records, then the proof's challenge, the Agent's
/// confirmation and the acceptance.
fn prove_route(peer: &mut UnixStream, client: [u8; 16], server: [u8; 16]) {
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
    peer.write_all(&remote).unwrap();
    let nonce = [0x63; 32];
    let challenge = proof(
        protocol::TLShareRDMAProofChallenge as u64,
        &nonce,
        &client,
        &server,
    );
    peer.write_all(&challenge).unwrap();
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
    let accepted = proof(
        protocol::TLShareRDMAProofAccepted as u64,
        &nonce,
        &client,
        &server,
    );
    peer.write_all(&accepted).unwrap();
}
/// The server's side of a link hello on the route between the GIDs
/// `client` and `server`: the hello, a query that requires RDMA with Link,
/// which names no session and no link; its answer, a config that names a
/// link's cells, the link `link` and no channel; then the route exchange
/// and the proof of the link's queue pair. The Agent's end closes the
/// channel once it has the acceptance.
pub(crate) fn serve_link(
    peer: &mut UnixStream,
    trust: [u8; 16],
    share: [u8; 16],
    (client, server): ([u8; 16], [u8; 16]),
    link: [u8; 16],
) {
    let mut hello = vec![0; size_of::<protocol::TLShareHelloWire>()];
    peer.read_exact(&mut hello).unwrap();
    let mut expected = vec![0; size_of::<protocol::TLShareHelloWire>()];
    put_u32(&mut expected, 0, protocol::TLShareHelloMagic as u32);
    put_u32(&mut expected, 4, protocol::TLShareProtocolVersion as u32);
    put_u32(
        &mut expected,
        8,
        (protocol::TLShareFlagAccessQuery
            | protocol::TLShareFlagRequireRDMA
            | protocol::TLShareFlagLink) as u32,
    );
    expected[16..32].copy_from_slice(&share);
    expected[32..48].copy_from_slice(&trust);
    expected[96..112].copy_from_slice(&client);
    expected[112..128].copy_from_slice(&server);
    // The whole record: no session, no link, and the route's two GIDs.
    assert_eq!(hello, expected);
    let mut answer = config(trust, share, 0, false, false);
    // A link has no channel yet, and its hello opens no session.
    put_u32(&mut answer, 120, 0);
    answer[36..52].copy_from_slice(&link);
    answer[156..204].fill(0);
    peer.write_all(&answer).unwrap();
    prove_route(peer, client, server);
    wait_for_end(peer);
}
/// How a share server answers a lane's hello: the link the hello must name,
/// the channel a granted lane's config names on the link `named`, and the
/// nonce of its Accepted, which is none for a server that proved no queue
/// pair.
#[derive(Clone, Copy)]
pub(crate) struct Attach {
    pub(crate) link: [u8; 16],
    pub(crate) channel: u32,
    pub(crate) named: [u8; 16],
    pub(crate) nonce: [u8; 32],
}
impl Attach {
    /// The answer that opens `channel` on `link`.
    pub(crate) fn on(link: [u8; 16], channel: u32) -> Self {
        Self {
            link,
            channel,
            named: link,
            nonce: [0; 32],
        }
    }
}
/// The server's side of an RDMA lane's handshake: the hello, a lane's with
/// Attach and the link's ID, which a lane beyond the first sends with its
/// primary's session; its answer, a config with the lane's status and, for
/// a granted lane, the link and the channel `attach` names; and, for a
/// granted lane, the proof's Accepted with no nonce. There is no route
/// exchange and no proof: the link was proved when it was made. `reached`
/// runs once the hello is in, before the answer.
pub(crate) fn serve_attach(
    peer: &mut UnixStream,
    trust: [u8; 16],
    share: [u8; 16],
    lane: Lane,
    attach: Attach,
    reached: impl FnOnce(),
) {
    let (client, server) = lane_gids(lane.index);
    let mut hello = vec![0; size_of::<protocol::TLShareHelloWire>()];
    peer.read_exact(&mut hello).unwrap();
    // A write lane names its place among the read lanes, whatever their
    // count, and its session, as a lane beyond the first does.
    let striped = lane.count > 1 || lane.write_lane;
    let flags = protocol::TLShareFlagAttach
        | if lane.writable {
            protocol::TLShareFlagReadWrite
        } else {
            0
        }
        | if lane.write_lane {
            protocol::TLShareFlagWriteLane
        } else if striped {
            protocol::TLShareFlagStripedRead
        } else {
            0
        };
    let mut expected = vec![0; size_of::<protocol::TLShareHelloWire>()];
    put_u32(&mut expected, 0, protocol::TLShareHelloMagic as u32);
    put_u32(&mut expected, 4, protocol::TLShareProtocolVersion as u32);
    put_u32(&mut expected, 8, flags as u32);
    if striped {
        put_u32(
            &mut expected,
            12,
            (u32::from(lane.count) << 16) | u32::from(lane.index),
        );
    }
    expected[16..32].copy_from_slice(&share);
    expected[32..48].copy_from_slice(&trust);
    if lane.index > 0 || lane.write_lane {
        expected[48..64].fill(0x41);
        expected[64..96].fill(0x42);
    }
    expected[96..112].copy_from_slice(&client);
    expected[112..128].copy_from_slice(&server);
    expected[128..144].copy_from_slice(&attach.link);
    // The whole record: a lane's hello, with Attach and the link's ID.
    assert_eq!(hello, expected);
    reached();
    let mut answer = config(trust, share, lane.status, false, lane.writable);
    if lane.status == 0 {
        put_u32(&mut answer, 120, attach.channel);
        answer[36..52].copy_from_slice(&attach.named);
    }
    peer.write_all(&answer).unwrap();
    if lane.status != 0 {
        return;
    }
    let accepted = proof(
        protocol::TLShareRDMAProofAccepted as u64,
        &attach.nonce,
        &client,
        &server,
    );
    peer.write_all(&accepted).unwrap();
}
/// The server's side of a metadata sibling's handshake: authenticated TCP
/// for metadata alone, under its primary's session, answered with `status`
/// and `channel`, which a share server leaves 0.
pub(crate) fn serve_metadata(
    peer: &mut UnixStream,
    trust: [u8; 16],
    share: [u8; 16],
    writable: bool,
    status: u32,
    channel: u32,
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
    put_u32(&mut answer, 120, channel);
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
    /// Waits for the reader to close its end.
    pub(crate) fn assert_closed(&self) {
        assert!(self.closed.wait(), "the reader's end of the channel closed");
    }
}

// MARK: RDMA sessions

/// A link ID no other link of this process has.
fn link_id() -> [u8; 16] {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    let mut id = [0x4c; 16];
    id[8..].copy_from_slice(&NEXT.fetch_add(1, Ordering::Relaxed).to_be_bytes());
    id
}
/// Attaches a folder of `share` to the link to `peer` over `route`, a
/// lane's, as the Agent does before it hands the lane its credential. A
/// link that has to be made is made with a link hello this binary's share
/// server answers under a new ID.
pub(crate) fn attach(peer: Peer, trust: [u8; 16], share: [u8; 16], route: &Route) -> Folder {
    let link = link_id();
    let gids = (route.client, route.server);
    let folder = Folder::attach(peer, route, trust, share, move |mut stream| {
        serve_link(&mut stream, trust, share, gids, link);
    })
    .expect("the folder attaches");
    let region = folder.region();
    if let Some(endpoint) = folder.endpoint() {
        assert_eq!(region.link, link, "the link the server named");
        // The link's proof: one receive and one SEND, on its own queue pair.
        assert_eq!(endpoint.proof_posts(), (1, 1));
    }
    assert!(region.bytes != 0 && folder.named());
    assert!(peer.linked(route));
    folder
}
/// The made-up device of the link `folder`'s attach made.
pub(crate) fn device(folder: &Folder) -> &'static Endpoint {
    folder.endpoint().expect("the attach made the link")
}
/// The share server's side of the control channel of a lane that attaches
/// `folder`: the lane's hello and its answer on the folder's link, with the
/// link's queue pair told the channel before the answer.
pub(crate) fn admit(
    peer: &mut UnixStream,
    trust: [u8; 16],
    share: [u8; 16],
    lane: Lane,
    folder: &Folder,
) {
    let answer = Attach::on(folder.region().link, FIRST);
    let endpoint = device(folder);
    serve_attach(peer, trust, share, lane, answer, || endpoint.attach(FIRST));
}
/// The share server's side of the control channel of a write lane that
/// attaches `folder`: the write lane's hello and its answer, which names
/// `channel` on the folder's link, its read lane's. The link's queue pair
/// is told nothing: no cell of the lane's travels in these cases.
pub(crate) fn admit_writer(
    peer: &mut UnixStream,
    trust: [u8; 16],
    share: [u8; 16],
    lane: Lane,
    folder: &Folder,
    channel: u32,
) {
    let answer = Attach::on(folder.region().link, channel);
    serve_attach(peer, trust, share, lane, answer, || {});
}
/// An RDMA primary: the reader, its control channel's share server, the
/// folder the Agent holds for its lane, the made-up device of the link the
/// folder is attached to, and the peer.
pub(crate) struct Session {
    pub(crate) reader: Reader,
    pub(crate) control: Control,
    pub(crate) folder: Folder,
    pub(crate) endpoint: &'static Endpoint,
    pub(crate) peer: Peer,
}
/// An RDMA primary over the test route. The Agent attached its folder to a
/// link to a peer of the session's own, the reader's route carries the
/// folder's region and the link, and its control channel passes the Agent's
/// relay to a control server that answers for `files`, which the link's
/// queue pair serves too.
pub(crate) fn rdma_session(options: Options, files: Vec<File>) -> Session {
    rdma_session_with(options, files, None)
}
/// An RDMA primary as rdma_session makes one, which keeps its performance
/// page at `telemetry`.
pub(crate) fn rdma_session_with(
    mut options: Options,
    files: Vec<File>,
    telemetry: Option<&CStr>,
) -> Session {
    let peer = Peer::new();
    let (trust, share) = (options.trust, options.share);
    let folder = attach(peer, trust, share, &Route::lane(0));
    let endpoint = device(&folder);
    options.route.region = folder.region();
    let (client, local) = UnixStream::pair().unwrap();
    let mut remote = folder.relay(local);
    let lane = Lane::of(0, options.lanes as u8, options.write);
    let server = {
        let folder = folder.clone();
        thread::spawn(move || {
            admit(&mut remote, trust, share, lane, &folder);
            remote
        })
    };
    let lists = verbs::lists();
    let reader = Reader::connect_with(options, client.into_raw_fd(), telemetry)
        .expect("the reader attaches");
    let remote = server.join().unwrap();
    // The lane has no queue pair of its own: its handshake opened no
    // device, and the device's name is the route's, which the Agent's link
    // is on.
    assert_eq!(verbs::lists(), lists);
    assert_eq!(reader.device_name(), b"rdma_test");
    // The Agent unlinked the region's name when it bound the channel.
    assert!(!folder.named());
    endpoint.serve_files(&files, options.lanes, 0);
    Session {
        reader,
        control: Control::serve(remote, files),
        folder,
        endpoint,
        peer,
    }
}
/// Waits until the readers' streams have settled and the Agent has sent
/// what their reads left it to send: no READ on `endpoints` awaits its
/// closing ACK, and a further round finds nothing new.
pub(crate) fn settle(readers: &[&Reader], endpoints: &[&Endpoint]) {
    let snapshot = || -> Vec<u32> { endpoints.iter().map(|e| e.controls()).collect() };
    let mut last = Vec::new();
    for _ in 0..100 {
        for reader in readers {
            reader.queue(STREAM_QUEUE).fence();
        }
        assert!(
            eventually(|| endpoints.iter().all(|e| !e.awaiting_ack())),
            "every READ's closing ACK arrived"
        );
        let now = snapshot();
        if now == last {
            return;
        }
        last = now;
    }
    panic!("the streams settled");
}
/// Checks that nothing of the Agent's is left of `folder` once its lane's
/// control channel ended: its relay ended and it was detached, its region
/// has no name, and the queue pair of the link its attach made is
/// destroyed, with its device closed. The link deregistered its slab and,
/// after it, the extent that each folder whose channel opened on it had
/// brought.
pub(crate) fn released(folder: &Folder) {
    folder.assert_released();
    if let Some(endpoint) = folder.endpoint() {
        assert!(
            eventually(|| endpoint.opens() == (1, 1)),
            "the link's queue pair is destroyed and its device closed"
        );
        let trace = endpoint.trace();
        // The slab, and an extent for each folder whose channel opened.
        let regions = trace.matches('M').count().max(1);
        assert_eq!(
            trace,
            format!("Q{}SRPCL", "M".repeat(regions)),
            "the link retired once"
        );
    }
}
impl Session {
    /// Ends the session, which did not fail, and checks what it leaves:
    /// its control channel closed, and nothing of the Agent's.
    pub(crate) fn finish(self) {
        settle(&[&self.reader], &[self.endpoint]);
        assert!(!self.reader.failed());
        self.reader.quiesce();
        self.control.assert_closed();
        released(&self.folder);
        assert!(!self.peer.linked(&Route::lane(0)), "no link is left");
    }
}
/// Reads `length` bytes of `handle` at `offset` into a buffer guarded on
/// both sides, and checks them against the file's pattern.
pub(crate) fn read_pattern(reader: &Reader, handle: u64, offset: u64, length: u64) {
    let length = length as usize;
    let mut storage = vec![0xa5u8; length + 32];
    reader
        .read_into(handle, offset, &mut storage[16..16 + length])
        .expect("a read of the pattern");
    let mut expected = vec![0u8; length];
    pattern(handle, offset, &mut expected);
    if storage[16..16 + length] != expected[..] {
        let at = (0..length)
            .find(|&index| storage[16 + index] != expected[index])
            .unwrap();
        panic!("handle {handle} at {offset} for {length} differs at {at}");
    }
    assert!(storage[..16].iter().all(|byte| *byte == 0xa5));
    assert!(storage[16 + length..].iter().all(|byte| *byte == 0xa5));
}
