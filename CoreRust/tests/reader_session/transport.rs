//! The cases over an RDMA session on made-up verbs: retirement after the
//! stream's quiescence, the terminal report while cleanup waits on a held
//! stream, the control watch beside a stream in flight and after a failed
//! uplink, and the route proof's deadline.
use crate::{
    big_endian::put_u32,
    broker::{Credential, Server, Spy, broker, install},
    core::{EVENTS, Options, Reader, events, failure},
    hooks::{
        CLOSE_WATCH, CLOSED, DESTROYS, HeldSource, JOIN_QUEUE, JOINED, JUMPED, JUMPS,
        POLL_MILLISECONDS, RESUME_QUEUE, STREAM_QUEUE, Signal, WATCH_QUEUE, WATCHES, deliver,
        poll_pace, polls_scheduled, watch_on,
    },
    peer::{
        Control, EPOCH_STEP, File, Lane, TCP_WRITE, assert_peer_closed, assert_peer_open, config,
        eventually, fail_terminally, hold_queue, next_request, page, rdma_session,
        rdma_session_with, remove_scratch, response, resumed_server, scratch, serve_lane,
        serve_metadata, serve_rdma, tcp_session,
    },
    verbs::{ProofFault, set_proof_fault},
};
use errno::{Errno, set_errno};
use rotorfs_core::protocol;
use std::{
    ffi::{c_int, c_uint},
    fs,
    io::Write,
    net::Shutdown,
    os::{
        fd::IntoRawFd,
        unix::{
            fs::{FileExt, MetadataExt},
            net::UnixStream,
        },
    },
    sync::{Arc, atomic::Ordering, mpsc},
    thread,
    time::{Duration, Instant},
};

/// `RotorFSRDMARetirement`.
#[repr(C)]
struct Retirement {
    remaining: usize,
    error: c_int,
    stage: c_uint,
}
unsafe extern "C" {
    fn RotorFSReapRDMAResources() -> Retirement;
}

const PAYLOAD: u64 = protocol::TLRangePayloadBytes as u64;
/// The file the cases read: 66 payloads, behind handle 123.
fn files() -> Vec<File> {
    vec![File {
        path: b"/file",
        handle: 123,
        size: 66 * PAYLOAD,
    }]
}
fn open(reader: &Reader) -> u64 {
    let opened = reader.open(b"/file", false);
    assert!(opened.failure.is_none());
    assert_eq!(opened.handle, 123);
    opened.handle
}
/// Establishes read-ahead through 64 forward reads of one payload, then lets
/// the stream fill the first speculative range: 65 READs, each with its one
/// window ACK.
pub(crate) fn prime(reader: &Reader, handle: u64) {
    let endpoint = reader.endpoint();
    let frames = endpoint.frames();
    for index in 0..64 {
        let bytes = reader
            .read(handle, index * PAYLOAD, PAYLOAD as usize)
            .expect("a primed read");
        assert!(bytes[0] == 0 && bytes[PAYLOAD as usize - 1] == 0);
    }
    // The stream fills the range on its executor, after the last read
    // returned.
    assert!(eventually(2.0, || endpoint.frames() - frames == 2 * 65));
    thread::sleep(Duration::from_millis(10));
    reader.queue(STREAM_QUEUE).fence();
    assert_eq!(endpoint.frames() - frames, 2 * 65);
    assert!(!endpoint.awaiting_ack());
}
/// Consumes the speculative range, which admits the stream's next READ.
pub(crate) fn start_read_ahead(reader: &Reader, handle: u64) {
    let bytes = reader
        .read(handle, 64 * PAYLOAD, PAYLOAD as usize)
        .expect("a read-ahead read");
    assert!(bytes[0] == 0 && bytes[PAYLOAD as usize - 1] == 0);
}
fn open_descriptor(descriptor: c_int) -> bool {
    // SAFETY: a scalar query; a closed descriptor is valid input.
    unsafe { libc::fcntl(descriptor, libc::F_GETFD) >= 0 }
}

/// Reader retirement waits for the stream's quiescence: cleanup stops the
/// worker and joins the executor a held stream job occupies before it takes
/// the RDMA owner back from native code and retires it. Retirement releases
/// the queue pair first, then each dependency, with the control channel
/// still open and native's aliases already cleared; teardown keeps its
/// errno across the destructors' and the watch is cancelled once, after
/// them. A queue pair whose destruction fails keeps its group for a reap,
/// and an owner taken back is never retired twice.
pub(crate) fn retirement_after_quiescence() {
    for failure in [false, true] {
        let options = Options::rdma(true);
        let (reader, control) = rdma_session(options, files());
        let endpoint = reader.endpoint();
        let reader = Arc::new(reader);
        {
            let reader = Arc::clone(&reader);
            endpoint.inspect(move || {
                assert!(!reader.holds_transport(), "native's aliases are cleared");
                assert!(open_descriptor(reader.control), "the control stays open");
            });
        }
        let destroys = DESTROYS.load(Ordering::SeqCst);
        if failure {
            endpoint.fail_qp(libc::EBUSY);
            set_errno(Errno(libc::E2BIG));
            reader.invalidate();
        } else {
            let handle = open(&reader);
            prime(&reader, handle);
            let hold = endpoint.hold_post();
            start_read_ahead(&reader, handle);
            assert!(hold.entered.wait(2.0), "the stream posted its next READ");
            // Cleanup stops the worker, then joins the executor the job holds.
            JOIN_QUEUE.store(reader.queue(STREAM_QUEUE).0, Ordering::SeqCst);
            let finished = {
                let reader = Arc::clone(&reader);
                thread::spawn(move || {
                    set_errno(Errno(libc::E2BIG));
                    reader.invalidate();
                })
            };
            assert!(JOINED.wait(2.0), "cleanup reached the executor's join");
            thread::sleep(Duration::from_millis(20));
            assert!(!finished.is_finished());
            assert_eq!(endpoint.trace(), "", "nothing retires before the join");
            hold.release.signal();
            finished.join().unwrap();
        }
        let first = endpoint.first_errno().expect("a destructor ran");
        watch_on(&reader.queue(WATCH_QUEUE), |watch| {
            assert_eq!(watch.cancels.len(), 1, "the watch is cancelled once");
            let (error, before) = watch.cancels[0];
            assert_eq!(error, first, "teardown keeps its errno");
            assert!(before > destroys, "the watch goes after retirement");
        });
        assert_eq!(endpoint.trace(), if failure { "q" } else { "QMSRPCL" });
        assert!(!reader.holds_transport());
        control.assert_closed();
        // The owner taken back cannot be retired again.
        reader.invalidate();
        assert_eq!(endpoint.trace(), if failure { "q" } else { "QMSRPCL" });
        // A reap retries the retained group after the reader's teardown.
        endpoint.inspect(|| {});
        // SAFETY: the process-wide reap, with no retirement under way.
        let reaped = unsafe { RotorFSReapRDMAResources() };
        assert!(reaped.error == 0 && reaped.remaining == 0 && reaped.stage == 0);
        assert_eq!(
            endpoint.trace(),
            if failure { "qQMSRPCL" } else { "QMSRPCL" }
        );
        endpoint.inspect(|| {});
    }
}

/// The terminal report reaches the broker before cleanup closes the relay:
/// the report is visible while cleanup still waits on the held stream, and
/// the relay is open when the broker hears it. A session that only failed
/// asks the broker for nothing until its poll.
pub(crate) fn terminal_report_precedes_blocked_cleanup() {
    POLL_MILLISECONDS.store(60_000, Ordering::SeqCst);
    let options = Options::rdma(true);
    let (reader, control) = rdma_session(options, files());
    let endpoint = reader.endpoint();
    let handle = open(&reader);
    prime(&reader, handle);
    let mut spy = Spy::new(options.connection);
    let observed = control.descriptor();
    spy.observer = Some(Box::new(move || {
        assert_eq!(JOINED.pending(), 0, "the report precedes cleanup's join");
        assert_peer_open(observed);
    }));
    let spy = install(spy);
    let hold = endpoint.hold_post();
    start_read_ahead(&reader, handle);
    assert!(hold.entered.wait(2.0));
    JOIN_QUEUE.store(reader.queue(STREAM_QUEUE).0, Ordering::SeqCst);
    control.unsolicited();
    assert!(eventually(2.0, || spy.terminal() == 1));
    assert!(JOINED.wait(2.0), "cleanup reached the executor's join");
    assert!(reader.failed());
    assert_eq!(spy.credentials(), 0);
    // The report is visible while cleanup is blocked and the relay open, so
    // the relay's end cannot be classified first.
    assert_peer_open(observed);
    hold.release.signal();
    control.assert_closed();
    reader.quiesce();
    assert_eq!(spy.terminal(), 1);
    assert_eq!(spy.credentials(), 0);
    POLL_MILLISECONDS.store(20, Ordering::SeqCst);
}

/// The stream sends its READ on the uplink and waits for RDMA with no reply
/// pending on the control channel: the watch stays live, and an idle channel
/// delivers it nothing. The channel's end while the stream waits fails the
/// session at once as transport loss, before the stream drains and without
/// a terminal report.
pub(crate) fn control_watch_respects_read_ahead() {
    let options = Options::rdma(true);
    let (reader, control) = rdma_session(options, files());
    let endpoint = reader.endpoint();
    let handle = open(&reader);
    prime(&reader, handle);
    let watch_queue = reader.queue(WATCH_QUEUE);
    watch_queue.fence();
    let mut before = 0;
    watch_on(&watch_queue, |watch| before = watch.events);
    let spy = install(Spy::new(options.connection));
    let hold = endpoint.hold_poll();
    let frames = endpoint.frames();
    start_read_ahead(&reader, handle);
    assert!(hold.entered.wait(2.0), "the stream waits for its data");
    // The READ left on the uplink; nothing reached the control channel.
    assert!(endpoint.frames() == frames + 1 && endpoint.awaiting_ack());
    thread::sleep(Duration::from_millis(20));
    watch_queue.fence();
    assert!(!reader.failed() && spy.terminal() == 0);
    watch_on(&watch_queue, |watch| {
        assert_eq!(watch.events, before, "an idle channel spins nothing");
    });
    control.shutdown();
    // The end marks the session failed before the held stream drains.
    assert!(eventually(2.0, || reader.failed()));
    assert_eq!(spy.terminal(), 0);
    hold.release.signal();
    reader.queue(STREAM_QUEUE).fence();
    watch_queue.fence();
    assert!(reader.failed() && spy.terminal() == 0);
    reader.quiesce();
}

/// An old watch handler held on its queue through terminal failure and a
/// rebind never acts on the replacement watch, and its duplicate of the old
/// channel is closed only once it returns.
pub(crate) fn stale_watch_event_after_rebind() {
    let options = Options::rdma(true);
    let (reader, control) = rdma_session(options, files());
    let endpoint = reader.endpoint();
    let handle = open(&reader);
    prime(&reader, handle);
    let watch_queue = reader.queue(WATCH_QUEUE);
    watch_queue.fence();
    let (mut source, mut descriptor, mut handler, mut context) = (0, -1, None, 0);
    watch_on(&watch_queue, |watch| {
        (source, descriptor, handler, context) =
            (watch.source, watch.descriptor, watch.handler, watch.context);
    });
    // The case holds the source, and with it its handler's context.
    let held = HeldSource::new(source);
    let handler = handler.expect("the watch's handler");
    let spy = install(Spy::new(options.connection));
    let (served, resumed) = mpsc::channel();
    let mut handed = false;
    spy.respond(move |_| {
        let (trust, share) = (options.trust, options.share);
        (!std::mem::replace(&mut handed, true)).then(|| {
            (
                Credential::tcp(trust, share, b"Test"),
                Some(resumed_server(
                    TCP_WRITE,
                    trust,
                    share,
                    config(trust, share, 0, true, true),
                    served.clone(),
                )),
            )
        })
    });
    let hold = endpoint.hold_poll();
    start_read_ahead(&reader, handle);
    assert!(hold.entered.wait(2.0));
    let stale = Arc::new((Signal::new(), Signal::new()));
    let finished = Arc::new(Signal::new());
    {
        let (stale, finished) = (Arc::clone(&stale), Arc::clone(&finished));
        watch_queue.submit(move || {
            stale.0.signal();
            assert!(stale.1.wait(5.0), "the case released the stale event");
            deliver(handler, context);
            finished.signal();
        });
    }
    assert!(stale.0.wait(2.0));
    // The resume queue is held until the case has seen the failure, so the
    // poll the failure schedules cannot rebind the session first.
    let resume = hold_queue(&reader.queue(RESUME_QUEUE));
    // The stream fails; the next operation finds its failure, fails the
    // session terminally and cancels the watch, whose cancellation waits
    // behind the held handler.
    hold.release.signal();
    let failed = reader.stat(b"/after-the-stream");
    assert_eq!(failed.failure.map(|(code, _)| code), Some(libc::EIO));
    assert!(reader.failed() && spy.terminal() == 1);
    resume.signal();
    // The poll's credential rebinds the reader onto authenticated TCP.
    assert!(eventually(2.0, || !reader.failed()));
    let resumed = resumed.recv_timeout(Duration::from_secs(2)).unwrap();
    let outcome = rotorfs_core::broker::TLConnectionBrokerResumeOutcomeResumed as u64;
    assert!(eventually(2.0, || spy.outcome(outcome) == 1));
    watch_on(&watch_queue, |watch| {
        assert!(watch.source != source && watch.descriptor != descriptor);
    });
    control.assert_closed();
    // The old duplicate stays open while its held handler may still read it.
    assert!(open_descriptor(descriptor));
    CLOSE_WATCH.store(descriptor, Ordering::SeqCst);
    stale.1.signal();
    assert!(finished.wait(2.0));
    drop(held);
    assert!(
        CLOSED.wait(2.0),
        "the old duplicate closes after its handler"
    );
    assert!(!reader.failed() && spy.terminal() == 1);
    resumed.shutdown(std::net::Shutdown::Both).unwrap();
    assert!(eventually(2.0, || reader.failed()));
    watch_queue.fence();
    assert_eq!(spy.terminal(), 1);
    reader.quiesce();
}

/// A stream READ whose uplink post fails leaves the watch live: the
/// channel's end afterwards still fails the session as transport loss.
pub(crate) fn control_watch_rearms_after_send_failure() {
    let options = Options::rdma(true);
    let (reader, control) = rdma_session(options, files());
    let endpoint = reader.endpoint();
    let handle = open(&reader);
    prime(&reader, handle);
    let spy = install(Spy::new(options.connection));
    endpoint.fail_uplink(libc::EPIPE);
    start_read_ahead(&reader, handle);
    reader.queue(STREAM_QUEUE).fence();
    assert!(!endpoint.uplink_failure_pending() && !endpoint.awaiting_ack());
    assert!(!reader.failed());
    control.shutdown();
    assert!(eventually(2.0, || reader.failed()));
    reader.quiesce();
    assert!(reader.failed() && spy.terminal() == 0);
}

/// The route proof ends at its deadline: a server that never sends its
/// challenge, and a proof receive that never completes, each fail the
/// handshake with ETIMEDOUT once the handshake thread's raw clock passes
/// the deadline, a minute ahead, well before the ten seconds a missed
/// deadline would take.
pub(crate) fn proof_deadline() {
    for fault in [ProofFault::NoChallenge, ProofFault::NoCompletion] {
        let options = Options::rdma(true);
        set_proof_fault(fault);
        let (client, mut peer) = UnixStream::pair().unwrap();
        let server = thread::spawn(move || serve_rdma(&mut peer, options, fault));
        JUMPS.store(0, Ordering::SeqCst);
        let started = Instant::now();
        let failure = Reader::connect(options, client.into_raw_fd()).err();
        JUMPED.store(0, Ordering::SeqCst);
        assert_eq!(failure.map(|(code, _)| code), Some(libc::ETIMEDOUT));
        assert!(
            JUMPS.load(Ordering::SeqCst) > 0,
            "the deadline passed by the jump"
        );
        assert!(started.elapsed() < Duration::from_secs(5));
        server.join().unwrap();
    }
}

/// A resumed credential rebuilds the whole read-lane family: the primary's
/// handshake alone acknowledges nothing; a lane the server refuses, or a
/// metadata sibling it refuses, fails the resume and leaves the epoch; a
/// family that took answers once, its lane has no watch of its own, and a
/// lane's failure schedules no poll. A fresh one-lane TCP credential then
/// discards the stripe count, the lanes' channels, routes and the parent
/// session.
pub(crate) fn resume_rebuilds_read_lane_family() {
    let lane_socket = broker().socket("LANE01");
    let metadata_socket = broker().socket("METADA");
    for writable in [false, true] {
        for reject in 0..=2 {
            let options = Options::tcp(writable);
            let (trust, share) = (options.trust, options.share);
            let (reader, mut first) = tcp_session(options);
            let generation = reader.generation();
            let spy = install(Spy::new(options.connection));
            let gate = Arc::new((Signal::new(), Signal::new()));
            let (primary_sent, primary_peer) = mpsc::channel();
            let (child_sent, child_peer) = mpsc::channel();
            let (metadata_sent, metadata_peer) = mpsc::channel();
            let mut primary = Credential::lane(trust, share, 0);
            primary.writable = writable;
            primary.lanes = vec![lane_socket.clone()];
            primary.metadata = metadata_socket.clone();
            let mut child = Credential::lane(trust, share, 1);
            child.writable = writable;
            let mut metadata = Credential::lane(trust, share, 0);
            metadata.writable = writable;
            let mut delivered = false;
            {
                let gate = Arc::clone(&gate);
                spy.respond(move |ask| {
                    assert_eq!(ask.write, writable);
                    let striped = move |index, status| Lane {
                        index,
                        count: 2,
                        writable,
                        status,
                        fault: ProofFault::None,
                    };
                    match ask.socket.as_str() {
                        "LANE01" => {
                            let (gate, sent) = (Arc::clone(&gate), child_sent.clone());
                            let status = if reject == 1 { libc::EIO as u32 } else { 0 };
                            let server: Server = Box::new(move |mut peer: UnixStream| {
                                let lane = striped(1, status);
                                serve_lane(&mut peer, trust, share, lane, Some((&gate.0, &gate.1)));
                                let _ = sent.send(peer.try_clone().unwrap());
                                // A lane asked anything is answered with a
                                // response it cannot accept.
                                while let Some((request, _)) = next_request(&mut peer) {
                                    let mut answer = response(&request);
                                    put_u32(&mut answer, 0, 0);
                                    if peer.write_all(&answer).is_err() {
                                        break;
                                    }
                                }
                            });
                            Some((child.clone(), Some(server)))
                        }
                        "METADA" => {
                            let sent = metadata_sent.clone();
                            let status = if reject == 2 { libc::EACCES as u32 } else { 0 };
                            let server: Server = Box::new(move |mut peer: UnixStream| {
                                serve_metadata(&mut peer, trust, share, writable, status);
                                let _ = sent.send(peer);
                            });
                            Some((metadata.clone(), Some(server)))
                        }
                        socket => {
                            assert_eq!(socket, "BROKER");
                            (!std::mem::replace(&mut delivered, true)).then(|| {
                                let sent = primary_sent.clone();
                                let server: Server = Box::new(move |mut peer: UnixStream| {
                                    serve_lane(&mut peer, trust, share, striped(0, 0), None);
                                    let _ = sent.send(peer);
                                });
                                (primary.clone(), Some(server))
                            })
                        }
                    }
                });
            }
            fail_terminally(&reader, &mut first, &spy);
            assert!(gate.0.wait(2.0), "the lane's hello arrived");
            // A primary handshake alone cannot acknowledge a resumed mount.
            assert!(reader.failed() && spy.outcomes() == 0);
            gate.1.signal();
            assert!(eventually(2.0, || spy.outcomes() == 1));
            let primary_peer = primary_peer.recv_timeout(Duration::from_secs(2)).unwrap();
            let child_peer = child_peer.recv_timeout(Duration::from_secs(2)).unwrap();
            POLL_MILLISECONDS.store(500, Ordering::SeqCst);
            if reject != 0 {
                assert!(reader.failed() && reader.generation() == generation);
                let failed =
                    rotorfs_core::broker::TLConnectionBrokerResumeOutcomeTransportFailure as u64;
                assert_eq!(spy.outcome(failed), 1);
                assert_peer_closed(&primary_peer);
            } else {
                assert!(!reader.failed() && reader.generation() > generation);
                assert_eq!(reader.writable(), writable);
                assert_eq!(
                    spy.outcome(
                        rotorfs_core::broker::TLConnectionBrokerResumeOutcomeResumed as u64
                    ),
                    1
                );
                let lane = Reader::newest_lane();
                // Only a primary watches its control channel.
                let watch = lane.queue(WATCH_QUEUE);
                assert!(
                    !WATCHES
                        .lock()
                        .unwrap()
                        .iter()
                        .any(|source| source.queue == watch.0.addr())
                );
                // The resume that took has finished on the primary's queue,
                // so the polls counted there are all it will have scheduled.
                let primary_resume = reader.queue(RESUME_QUEUE);
                primary_resume.fence();
                let primary_polls = polls_scheduled(&primary_resume);
                if writable {
                    child_peer.shutdown(Shutdown::Both).unwrap();
                    assert!(lane.stat(b"/lost-child").failure.is_some());
                    // The lane released its channel; the primary keeps the
                    // loss as its reason.
                    assert!(reader.stat(b"/lost-group").failure.is_some());
                    assert!(reader.failed() && spy.terminal() == 1);
                } else {
                    assert!(lane.stat(b"/malformed").failure.is_some());
                    assert!(lane.failed());
                }
                // Only the primary polls: a lane's failure schedules nothing,
                // and only the primary's own failure schedules its poll,
                // before the failing operation returns (a refused poll then
                // schedules the next).
                assert_eq!(polls_scheduled(&lane.queue(RESUME_QUEUE)), 0);
                let scheduled = polls_scheduled(&primary_resume) - primary_polls;
                assert!(if writable {
                    scheduled >= 1
                } else {
                    scheduled == 0
                });
                assert_eq!(spy.terminal(), 1);
                if writable {
                    assert_peer_closed(&primary_peer);
                } else {
                    // The server's lane group closes the primary on a lane
                    // loss; the primary's watch finds it.
                    primary_peer.shutdown(Shutdown::Both).unwrap();
                    assert!(eventually(2.0, || reader.failed()));
                    assert_eq!(spy.terminal(), 1);
                }
            }
            // A fresh one-lane TCP credential replaces the family.
            let (tcp_sent, tcp_peer) = mpsc::channel();
            let mut handed = false;
            spy.respond(move |ask| {
                assert_eq!(ask.socket, "BROKER");
                (!std::mem::replace(&mut handed, true)).then(|| {
                    let mut credential = Credential::tcp(trust, share, b"Test");
                    credential.writable = writable;
                    let flags = protocol::TLShareFlagBulkTCP
                        | if writable {
                            protocol::TLShareFlagReadWrite
                        } else {
                            0
                        };
                    let config = config(trust, share, 0, true, writable);
                    let server =
                        resumed_server(flags as u64, trust, share, config, tcp_sent.clone());
                    (credential, Some(server))
                })
            });
            POLL_MILLISECONDS.store(20, Ordering::SeqCst);
            assert!(eventually(3.0, || !reader.failed()));
            assert_eq!(reader.writable(), writable);
            assert_eq!(reader.device_name(), b"authenticated_tcp");
            let _tcp_peer = tcp_peer.recv_timeout(Duration::from_secs(2)).unwrap();
            reader.quiesce();
            assert_peer_closed(&child_peer);
            match metadata_peer.recv_timeout(Duration::from_millis(if reject == 1 {
                0
            } else {
                2000
            })) {
                Ok(peer) => {
                    assert_ne!(
                        reject, 1,
                        "a refused lane ends the resume before the sibling"
                    );
                    assert_peer_closed(&peer);
                }
                Err(_) => assert_eq!(reject, 1),
            }
        }
    }
}

/// A resumed credential whose metadata relay is another spelling of a relay
/// the session already holds, the broker's own or an admitted lane's, is
/// refused before the broker is asked for it: asking would replace that
/// relay. The resume fails as a transport failure, logged with the alias's
/// refusal, and the relay is never asked for a second credential.
pub(crate) fn metadata_relay_alias_is_refused_before_the_broker() {
    let lane_socket = broker().socket("LANE01");
    for (relay, lanes) in [("BROKER", 0u8), ("LANE01", 1)] {
        let alias = String::from_utf8(broker().socket(relay))
            .unwrap()
            .replace("/b/", "/b/./")
            .into_bytes();
        let options = Options::tcp(true);
        let (trust, share) = (options.trust, options.share);
        let (reader, mut first) = tcp_session(options);
        let spy = install(Spy::new(options.connection));
        let (primary_sent, primary_peer) = mpsc::channel();
        let (lane_sent, lane_peer) = mpsc::channel();
        let mut primary = Credential::lane(trust, share, 0);
        primary.lanes = (0..lanes).map(|_| lane_socket.clone()).collect();
        primary.metadata = alias;
        let count = lanes + 1;
        let lane = move |index| Lane {
            index,
            count,
            writable: true,
            status: 0,
            fault: ProofFault::None,
        };
        let mut asked = std::collections::HashSet::new();
        spy.respond(move |ask| {
            // A relay asked twice was asked through its alias.
            assert!(
                asked.insert(ask.socket.clone()),
                "{} asked again",
                ask.socket
            );
            // The refusal's poll comes after the case.
            POLL_MILLISECONDS.store(60_000, Ordering::SeqCst);
            let (sent, credential, lane) = match ask.socket.as_str() {
                "BROKER" => (primary_sent.clone(), primary.clone(), lane(0)),
                "LANE01" => (
                    lane_sent.clone(),
                    Credential::lane(trust, share, 1),
                    lane(1),
                ),
                socket => panic!("an unexpected broker socket {socket}"),
            };
            let server: Server = Box::new(move |mut peer: UnixStream| {
                serve_lane(&mut peer, trust, share, lane, None);
                let _ = sent.send(peer);
            });
            Some((credential, Some(server)))
        });
        EVENTS.lock().unwrap().clear();
        fail_terminally(&reader, &mut first, &spy);
        let failed = rotorfs_core::broker::TLConnectionBrokerResumeOutcomeTransportFailure as u64;
        assert!(eventually(2.0, || spy.outcome(failed) == 1));
        assert_eq!(spy.outcomes(), 1);
        assert_eq!(spy.credentials(), usize::from(lanes) + 1);
        let logged = || events("share_session_resume_failed");
        assert!(eventually(2.0, || !logged().is_empty()));
        assert_eq!(
            logged(),
            [failure(
                libc::EPROTO,
                "metadata relay aliases an admitted data relay"
            )]
        );
        assert!(reader.failed() && spy.terminal() == 1);
        let primary_peer = primary_peer.recv_timeout(Duration::from_secs(2)).unwrap();
        assert_peer_closed(&primary_peer);
        if lanes != 0 {
            let lane_peer = lane_peer.recv_timeout(Duration::from_secs(2)).unwrap();
            assert_peer_closed(&lane_peer);
        }
        reader.quiesce();
        POLL_MILLISECONDS.store(20, Ordering::SeqCst);
        assert_eq!(spy.credentials(), usize::from(lanes) + 1);
    }
}

/// How many of this process's descriptors are open on the file `page`
/// describes.
fn descriptors_on(page: &fs::Metadata) -> usize {
    // SAFETY: a query of this process's descriptor limit.
    let limit = unsafe { libc::getdtablesize() };
    (0..limit)
        .filter(|&descriptor| {
            let mut status = std::mem::MaybeUninit::<libc::stat>::uninit();
            // SAFETY: writable storage for one record; a closed descriptor
            // fails the call.
            let open = unsafe { libc::fstat(descriptor, status.as_mut_ptr()) } == 0;
            open && {
                // SAFETY: the successful call filled the record.
                let status = unsafe { status.assume_init() };
                status.st_dev as u64 == page.dev() && status.st_ino == page.ino()
            }
        })
        .count()
}

/// The cable is out and the resumed credential names the network: the
/// rebind replaces the device and both GIDs, and the server checks the
/// hello carries neither. The resumed session is a telemetry epoch of its
/// own: a fresh page at the kept path, a new inode with a new session ID
/// over zeroed counters, which the reader holds open until invalidation.
pub(crate) fn rebind_replaces_rdma_route_with_tcp() {
    let (directory, page_path) = scratch("t");
    let path = directory.join("t");
    let options = Options::rdma(true);
    let (reader, control) = rdma_session_with(options, files(), Some(&page_path));
    assert_eq!(reader.generation(), 1);
    let (interrupted, read, written) = page(&page_path).expect("the reader's page");
    assert!(read == 0 && written == 0);
    let counters = fs::OpenOptions::new().write(true).open(&path).unwrap();
    counters.write_all_at(&4096u64.to_ne_bytes(), 32).unwrap();
    counters.write_all_at(&2048u64.to_ne_bytes(), 40).unwrap();
    drop(counters);
    assert_eq!(page(&page_path), Some((interrupted, 4096, 2048)));
    let spy = install(Spy::new(options.connection));
    let (served, resumed) = mpsc::channel();
    let mut handed = false;
    spy.respond(move |_| {
        let (trust, share) = (options.trust, options.share);
        (!std::mem::replace(&mut handed, true)).then(|| {
            let config = config(trust, share, 0, true, true);
            let server = resumed_server(TCP_WRITE, trust, share, config, served.clone());
            (Credential::tcp(trust, share, b"Test"), Some(server))
        })
    });
    control.unsolicited();
    assert!(eventually(2.0, || spy.terminal() == 1));
    // The kept directory still holds the interrupted session's page.
    let interrupted_page = fs::metadata(&path).unwrap();
    assert!(eventually(2.0, || !reader.failed()));
    let _resumed = resumed.recv_timeout(Duration::from_secs(2)).unwrap();
    assert_eq!(reader.device_name(), b"authenticated_tcp");
    assert_eq!(reader.generation(), EPOCH_STEP + 1);
    let (session, read, written) = page(&page_path).expect("the resumed page");
    assert_ne!(session, interrupted);
    assert!(read == 0 && written == 0);
    // A fresh inode, so the Agent re-opening the path reads this session's
    // counters and not the frozen ones it was left.
    let resumed_page = fs::metadata(&path).unwrap();
    assert_ne!(resumed_page.ino(), interrupted_page.ino());
    assert_eq!(descriptors_on(&resumed_page), 1);
    // Invalidation closes the page and leaves its file.
    reader.quiesce();
    assert_eq!(descriptors_on(&resumed_page), 0);
    remove_scratch(&directory);
}

/// Each RDMA session proves its own queue pair, whose uplink starts at
/// sequence 1: the resumed session's first READ is its new queue pair's
/// first frame. A resumed RDMA session attaches its metadata sibling.
pub(crate) fn rdma_reproof_restarts_the_uplink() {
    let metadata_socket = broker().socket("METADA");
    let options = Options::rdma(true);
    let (trust, share) = (options.trust, options.share);
    let (reader, control) = rdma_session(options, files());
    let spy = install(Spy::new(options.connection));
    let first = reader.endpoint();
    let handle = open(&reader);
    reader.read(handle, 0, PAYLOAD as usize).unwrap();
    // The READ and its ACK, from sequence 1 on (the made-up server checks
    // each frame's sequence).
    assert_eq!(first.frames(), 2);
    let (served, resumed) = mpsc::channel();
    let (sibling_sent, sibling) = mpsc::channel();
    let mut handed = false;
    spy.respond(move |ask| match ask.socket.as_str() {
        "METADA" => {
            let sent = sibling_sent.clone();
            let server: Server = Box::new(move |mut peer: UnixStream| {
                serve_metadata(&mut peer, trust, share, true, 0);
                let _ = sent.send(peer);
            });
            Some((Credential::rdma(trust, share, b"Test"), Some(server)))
        }
        _ => (!std::mem::replace(&mut handed, true)).then(|| {
            let mut credential = Credential::rdma(trust, share, b"Test");
            credential.metadata = metadata_socket.clone();
            let sent = served.clone();
            let server: Server = Box::new(move |mut peer: UnixStream| {
                serve_rdma(&mut peer, options, ProofFault::None);
                let _ = sent.send(Control::serve(peer, files()));
            });
            (credential, Some(server))
        }),
    });
    control.unsolicited();
    assert!(eventually(2.0, || spy.terminal() == 1));
    assert!(eventually(2.0, || !reader.failed()));
    let control = resumed.recv_timeout(Duration::from_secs(2)).unwrap();
    let sibling = sibling.recv_timeout(Duration::from_secs(2)).unwrap();
    let second = reader.endpoint();
    assert!(
        !std::ptr::eq(first, second),
        "the resume made its own endpoint"
    );
    second.serve_files(&files(), 1, 0);
    let handle = open(&reader);
    reader.read(handle, 0, PAYLOAD as usize).unwrap();
    assert_eq!(second.frames(), 2);
    control.unsolicited();
    assert!(eventually(2.0, || spy.terminal() == 2));
    reader.quiesce();
    assert_peer_closed(&sibling);
}

/// A lane whose device loses its peer posts nothing more, and its session
/// fails as a lost connection. The handshake starts the lane's link watch
/// on its device, and IOKit's report that the device's peer interface
/// ended, as a pulled cable ends it, fences the lane and marks it lost: the
/// next read the cache cannot serve answers EIO, no work request reaches
/// the device after the loss, and the session fails without a terminal
/// report to the broker, as an ended relay does, while its control is
/// still open. The watcher logs the loss.
pub(crate) fn lost_link_fences_the_lane() {
    crate::iokit_hooks::interface(b"rdma_test", 7);
    let options = Options::rdma(false);
    let (reader, control) = rdma_session(options, files());
    let n = crate::iokit_hooks::notification().expect("the watcher started");
    assert_eq!(n.kind.as_bytes(), b"IOServiceTerminate");
    assert_eq!(n.class.as_bytes(), b"AppleThunderboltRDMAPeerInterface");
    assert!(n.queued && n.drained);
    let spy = install(Spy::new(options.connection));
    let endpoint = reader.endpoint();
    let handle = open(&reader);
    reader
        .read(handle, 0, PAYLOAD as usize)
        .expect("a read before the loss");
    reader.queue(STREAM_QUEUE).fence();
    let requests = endpoint.requests();
    assert_eq!(crate::iokit_hooks::end(Some(7)), 0);
    let lines = crate::iokit_hooks::logged("event=link_lost device=rdma_test lanes=1 ");
    assert_eq!(lines.len(), 1);
    assert!(!reader.failed());
    let failed = reader.read(handle, 32 * PAYLOAD, PAYLOAD as usize).err();
    assert_eq!(failed.map(|(code, _)| code), Some(libc::EIO));
    reader.queue(STREAM_QUEUE).fence();
    assert_eq!(endpoint.requests(), requests);
    assert!(reader.failed());
    assert_eq!(spy.terminal(), 0, "a lost link is no terminal end");
    assert!(
        eventually(2.0, || poll_pace() == 2000),
        "a session over one link asks for its resume at the ordinary pace, not {}",
        poll_pace()
    );
    reader.invalidate();
    control.assert_closed();
    assert_eq!(spy.terminal(), 0);
}
