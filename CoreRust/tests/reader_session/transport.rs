//! The cases over an RDMA session whose lane runs through its port:
//! retirement after the stream's quiescence, the terminal report while
//! cleanup waits for the stream's executor, the control watch beside a
//! stream in flight and after a stream that failed; a resume that rebuilds
//! a read-lane family, a metadata relay that aliases a data relay, and a
//! rebind from RDMA onto authenticated TCP.
use crate::{
    agent::{Peer, Route, retire_link},
    big_endian::put_u32,
    broker::{Credential, Server, Spy, broker, install},
    core::{EVENTS, Options, Reader, events, failure},
    hooks::{
        CLOSE_WATCH, CLOSED, HORIZON, HeldSource, JOIN_QUEUE, JOINED, POLL_MILLISECONDS,
        RESUME_QUEUE, STREAM_QUEUE, Signal, WATCH_QUEUE, WATCHES, deliver, hold_polls, polls,
        polls_scheduled, watch_on,
    },
    peer::{
        Attach, EPOCH_STEP, FIRST, File, Lane, Session, TCP_WRITE, admit, assert_peer_closed,
        assert_peer_open, attach, config, device, eventually, fail_terminally, hold_queue,
        next_request, page, rdma_session, rdma_session_with, received, released, remove_scratch,
        response, resumed_server, scratch, serve_attach, serve_metadata, settle, tcp_session,
    },
    verbs::{Damage, Endpoint},
};
use rotorfs_core::protocol;
use std::{
    ffi::c_int,
    fs,
    io::Write,
    net::Shutdown,
    os::unix::{
        fs::{FileExt, MetadataExt},
        net::UnixStream,
    },
    sync::{Arc, atomic::Ordering, mpsc},
    thread,
    time::Duration,
};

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
/// the stream fill the first speculative range: 65 READs, each one REQUEST
/// cell and, since none is longer than a window, its one closing ACK, which
/// the Agent sends on the link whose made-up device is `endpoint`.
pub(crate) fn prime(reader: &Reader, endpoint: &Endpoint, handle: u64) {
    let controls = endpoint.controls();
    for index in 0..64 {
        let bytes = reader
            .read(handle, index * PAYLOAD, PAYLOAD as usize)
            .expect("a primed read");
        assert!(bytes[0] == 0 && bytes[PAYLOAD as usize - 1] == 0);
    }
    // The stream fills the range on its executor, after the last read
    // returned.
    assert!(eventually(|| endpoint.controls() - controls == 2 * 65));
    settle(&[reader], &[endpoint]);
    assert_eq!(endpoint.controls() - controls, 2 * 65);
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
/// worker and joins the stream's executor, which a held job occupies,
/// before it lets the lane's port go and closes the control channel. Until
/// the join nothing of the lane is let go: its watch is live, its control
/// channel is open, and the Agent holds the lane's folder on a link that is
/// up. After it the watch is cancelled once and the channel closes; the
/// Agent, whose relay then ends, lets the folder go and destroys the queue
/// pair of the link with its last folder, each dependency after it. A
/// second invalidation retires nothing again.
pub(crate) fn retirement_after_quiescence() {
    let options = Options::rdma(true);
    let Session {
        reader,
        control,
        folder,
        endpoint,
        peer,
    } = rdma_session(options, files());
    let handle = open(&reader);
    prime(&reader, endpoint, handle);
    let reader = Arc::new(reader);
    let (stream, watch) = (reader.queue(STREAM_QUEUE), reader.queue(WATCH_QUEUE));
    // Cleanup stops the worker, then joins the executor the job holds.
    let held = hold_queue(&stream);
    JOIN_QUEUE.store(stream.0, Ordering::SeqCst);
    let finished = {
        let reader = Arc::clone(&reader);
        thread::spawn(move || reader.invalidate())
    };
    assert!(JOINED.wait(), "cleanup reached the executor's join");
    assert!(!finished.is_finished());
    // Nothing retires before the join.
    watch_on(&watch, |watch| assert_eq!(watch.cancels, 0));
    assert!(open_descriptor(reader.control) && !control.reached_end());
    assert!(peer.linked(&Route::lane(0)));
    assert_eq!(endpoint.trace(), "");
    held.signal();
    finished.join().unwrap();
    watch_on(&watch, |watch| {
        assert_eq!(watch.cancels, 1, "the watch is cancelled once");
    });
    control.assert_closed();
    released(&folder);
    assert!(!peer.linked(&Route::lane(0)), "no link is left");
    // What was retired cannot be retired again.
    reader.invalidate();
    watch_on(&watch, |watch| assert_eq!(watch.cancels, 1));
    // The slab, and the extent the folder brought.
    assert_eq!(endpoint.trace(), "QMMSRPCL");
    assert_eq!(endpoint.opens(), (1, 1));
}

/// The terminal report reaches the broker before cleanup closes the relay:
/// the report is visible while cleanup still waits for the stream's
/// executor, which a held job occupies, and the relay is open when the
/// broker hears it. A session that only failed asks the broker for nothing
/// until its poll, which the case holds.
pub(crate) fn terminal_report_precedes_blocked_cleanup() {
    let resume_polls = hold_polls();
    let options = Options::rdma(true);
    let Session {
        reader,
        control,
        endpoint,
        ..
    } = rdma_session(options, files());
    let handle = open(&reader);
    prime(&reader, endpoint, handle);
    let mut spy = Spy::new(options.connection);
    let observed = control.descriptor();
    spy.observer = Some(Box::new(move || {
        assert_eq!(JOINED.pending(), 0, "the report precedes cleanup's join");
        assert_peer_open(observed);
    }));
    let spy = install(spy);
    let stream = reader.queue(STREAM_QUEUE);
    let held = hold_queue(&stream);
    JOIN_QUEUE.store(stream.0, Ordering::SeqCst);
    control.unsolicited();
    assert!(eventually(|| spy.terminal() == 1));
    assert!(JOINED.wait(), "cleanup reached the executor's join");
    assert!(reader.failed());
    assert_eq!(spy.credentials(), 0);
    // The report is visible while cleanup is blocked and the relay open, so
    // the relay's end cannot be classified first.
    assert_peer_open(observed);
    held.signal();
    control.assert_closed();
    reader.quiesce();
    assert_eq!(spy.terminal(), 1);
    assert_eq!(spy.credentials(), 0);
    assert_eq!(
        polls(&reader.queue(RESUME_QUEUE)),
        (1, 0),
        "the failure's resume poll is held"
    );
    drop(resume_polls);
}

/// The stream's READ leaves through the lane's port, and the stream waits
/// for its cells with no reply pending on the control channel: the watch
/// stays live, and an idle channel delivers it nothing. The channel's end
/// while the stream waits fails the session at once as transport loss,
/// before the server's answer to the stream arrives and without a terminal
/// report.
pub(crate) fn control_watch_respects_read_ahead() {
    let options = Options::rdma(true);
    let Session {
        reader,
        control,
        endpoint,
        ..
    } = rdma_session(options, files());
    let handle = open(&reader);
    prime(&reader, endpoint, handle);
    let watch_queue = reader.queue(WATCH_QUEUE);
    watch_queue.fence();
    let mut before = 0;
    watch_on(&watch_queue, |watch| before = watch.events);
    let spy = install(Spy::new(options.connection));
    let hold = endpoint.hold_read(None);
    let controls = endpoint.controls();
    start_read_ahead(&reader, handle);
    assert!(hold.entered.wait(), "the stream waits for its data");
    // The READ left in its REQUEST cell; nothing reached the control channel.
    assert!(endpoint.controls() == controls + 1 && endpoint.awaiting_ack());
    // The watch is live on a channel that holds nothing for it, so its
    // source has nothing to deliver, and what it delivered before has run.
    let mut watched = -1;
    watch_on(&watch_queue, |watch| {
        assert_eq!(watch.cancels, 0, "the watch is live");
        watched = watch.descriptor;
    });
    assert_peer_open(watched);
    watch_queue.fence();
    assert!(!reader.failed() && spy.terminal() == 0);
    watch_on(&watch_queue, |watch| {
        assert_eq!(watch.events, before, "an idle channel spins nothing");
    });
    control.shutdown();
    // The end marks the session failed while the stream's answer is held.
    assert!(eventually(|| reader.failed()));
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
    let Session {
        reader,
        control,
        endpoint,
        ..
    } = rdma_session(options, files());
    let handle = open(&reader);
    prime(&reader, endpoint, handle);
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
    // The server refuses the stream's next READ, once the case lets its
    // answer through.
    endpoint.refuse_next(libc::EIO as u32, Damage::None);
    let hold = endpoint.hold_read(None);
    start_read_ahead(&reader, handle);
    assert!(hold.entered.wait(), "the stream asked its next READ");
    let stale = Arc::new((Signal::new(), Signal::new()));
    let finished = Arc::new(Signal::new());
    {
        let (stale, finished) = (Arc::clone(&stale), Arc::clone(&finished));
        watch_queue.submit(move || {
            stale.0.signal();
            assert!(stale.1.wait(), "the case released the stale event");
            deliver(handler, context);
            finished.signal();
        });
    }
    assert!(stale.0.wait(), "the stale event holds the watch queue");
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
    assert!(eventually(|| !reader.failed()));
    let resumed = received(&resumed);
    let outcome = rotorfs_core::broker::TLConnectionBrokerResumeOutcomeResumed as u64;
    assert!(eventually(|| spy.outcome(outcome) == 1));
    watch_on(&watch_queue, |watch| {
        assert!(watch.source != source && watch.descriptor != descriptor);
    });
    control.assert_closed();
    // The old duplicate stays open while its held handler may still read it.
    assert!(open_descriptor(descriptor));
    CLOSE_WATCH.store(descriptor, Ordering::SeqCst);
    stale.1.signal();
    assert!(finished.wait(), "the stale event's handler returned");
    drop(held);
    assert!(CLOSED.wait(), "the old duplicate closes after its handler");
    assert!(!reader.failed() && spy.terminal() == 1);
    resumed.shutdown(std::net::Shutdown::Both).unwrap();
    assert!(eventually(|| reader.failed()));
    watch_queue.fence();
    assert_eq!(spy.terminal(), 1);
    reader.quiesce();
}

/// A stream READ that failed, here one the server refused, leaves the watch
/// live: the session has not failed until an operation meets the stream's
/// failure, and the channel's end before that still fails it as transport
/// loss.
pub(crate) fn control_watch_outlives_a_failed_stream() {
    let options = Options::rdma(true);
    let Session {
        reader,
        control,
        endpoint,
        ..
    } = rdma_session(options, files());
    let handle = open(&reader);
    prime(&reader, endpoint, handle);
    let spy = install(Spy::new(options.connection));
    let reads = endpoint.reads().0;
    endpoint.refuse_next(libc::EIO as u32, Damage::None);
    start_read_ahead(&reader, handle);
    reader.queue(STREAM_QUEUE).fence();
    assert!(endpoint.reads().0 == reads + 1 && !endpoint.awaiting_ack());
    assert!(!reader.failed());
    control.shutdown();
    assert!(eventually(|| reader.failed()));
    reader.quiesce();
    assert!(reader.failed() && spy.terminal() == 0);
}

/// A resumed credential rebuilds the whole read-lane family, each lane
/// attached to a link over its own route: the primary's handshake alone
/// acknowledges nothing; a lane the server refuses, or a metadata sibling
/// it refuses or answers with a channel number, fails the resume and leaves
/// the epoch; a family that took answers once, its lane has no watch of its
/// own, and a lane's failure schedules no poll. A fresh one-lane TCP
/// credential then discards the stripe count, the lanes' channels, routes
/// and the parent session.
pub(crate) fn resume_rebuilds_read_lane_family() {
    let lane_socket = broker().socket("LANE01");
    let metadata_socket = broker().socket("METADA");
    for writable in [false, true] {
        for reject in 0..=3 {
            let options = Options::tcp(writable);
            let (trust, share) = (options.trust, options.share);
            let (reader, mut first) = tcp_session(options);
            let generation = reader.generation();
            let spy = install(Spy::new(options.connection));
            let peer = Peer::new();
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
                        status,
                        ..Lane::of(index, 2, writable)
                    };
                    // The Agent attaches each lane's folder before it hands
                    // over the lane's credential.
                    let attached = |mut credential: Credential| {
                        let folder = attach(peer, trust, share, &credential.route());
                        credential.folder = Some(folder.clone());
                        (credential, folder)
                    };
                    match ask.socket.as_str() {
                        "LANE01" => {
                            let (gate, sent) = (Arc::clone(&gate), child_sent.clone());
                            let status = if reject == 1 { libc::EIO as u32 } else { 0 };
                            let (child, folder) = attached(child.clone());
                            let server: Server = Box::new(move |mut peer: UnixStream| {
                                let lane = striped(1, status);
                                let answer = Attach::on(folder.region().link, FIRST);
                                // The lane's hello is in: the case lets the
                                // answer go.
                                serve_attach(&mut peer, trust, share, lane, answer, || {
                                    gate.0.signal();
                                    assert!(gate.1.wait(), "the case released the lane");
                                    device(&folder).attach(FIRST);
                                });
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
                            Some((child, Some(server)))
                        }
                        "METADA" => {
                            let sent = metadata_sent.clone();
                            let status = if reject == 2 { libc::EACCES as u32 } else { 0 };
                            // A metadata sibling serves no RDMA lane: an
                            // answer that names a channel is refused.
                            let channel = u32::from(reject == 3);
                            let server: Server = Box::new(move |mut peer: UnixStream| {
                                serve_metadata(&mut peer, trust, share, writable, status, channel);
                                let _ = sent.send(peer);
                            });
                            Some((metadata.clone(), Some(server)))
                        }
                        socket => {
                            assert_eq!(socket, "BROKER");
                            (!std::mem::replace(&mut delivered, true)).then(|| {
                                let sent = primary_sent.clone();
                                let (primary, folder) = attached(primary.clone());
                                let server: Server = Box::new(move |mut peer: UnixStream| {
                                    admit(&mut peer, trust, share, striped(0, 0), &folder);
                                    let _ = sent.send(peer);
                                });
                                (primary, Some(server))
                            })
                        }
                    }
                });
            }
            fail_terminally(&reader, &mut first, &spy);
            assert!(gate.0.wait(), "the lane's hello arrived");
            // A primary handshake alone cannot acknowledge a resumed mount.
            assert!(reader.failed() && spy.outcomes() == 0);
            gate.1.signal();
            assert!(eventually(|| spy.outcomes() == 1));
            let primary_peer = received(&primary_peer);
            let child_peer = received(&child_peer);
            POLL_MILLISECONDS.store(500, Ordering::SeqCst);
            if reject != 0 {
                assert!(reader.failed() && reader.generation() == generation);
                let failed =
                    rotorfs_core::broker::TLConnectionBrokerResumeOutcomeTransportFailure as u64;
                assert_eq!(spy.outcome(failed), 1);
                assert_peer_closed(&primary_peer);
                if reject == 1 {
                    // The refused lane bound no channel, so its link did
                    // not go with its folder.
                    assert_peer_closed(&child_peer);
                    retire_link(peer, &Route::lane(1), trust, share);
                }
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
                    assert!(eventually(|| reader.failed()));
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
            assert!(eventually(|| !reader.failed()));
            assert_eq!(reader.writable(), writable);
            assert_eq!(reader.device_name(), b"authenticated_tcp");
            let _tcp_peer = received(&tcp_peer);
            reader.quiesce();
            assert_peer_closed(&child_peer);
            // A refused lane ends the resume before its sibling is asked
            // for: none is waited for.
            match metadata_peer.recv_timeout(if reject == 1 { Duration::ZERO } else { HORIZON }) {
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
/// refusal, and the relay is never asked for a second credential. The poll
/// the refusal schedules is held from the resume's start, so it cannot ask
/// the broker before the case's end.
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
        let lane = move |index| Lane::of(index, count, true);
        let peer = Peer::new();
        let mut asked = std::collections::HashSet::new();
        let (hold_sent, hold) = mpsc::channel();
        spy.respond(move |ask| {
            // A relay asked twice was asked through its alias.
            assert!(
                asked.insert(ask.socket.clone()),
                "{} asked again",
                ask.socket
            );
            if ask.socket == "BROKER" {
                // The resume's poll is under way: the refusal's comes after
                // the case.
                hold_sent.send(hold_polls()).unwrap();
            }
            let (sent, mut credential, lane) = match ask.socket.as_str() {
                "BROKER" => (primary_sent.clone(), primary.clone(), lane(0)),
                "LANE01" => (
                    lane_sent.clone(),
                    Credential::lane(trust, share, 1),
                    lane(1),
                ),
                socket => panic!("an unexpected broker socket {socket}"),
            };
            // The Agent attaches the lane before it hands over the credential.
            let folder = attach(peer, trust, share, &credential.route());
            credential.folder = Some(folder.clone());
            let server: Server = Box::new(move |mut peer: UnixStream| {
                admit(&mut peer, trust, share, lane, &folder);
                let _ = sent.send(peer);
            });
            Some((credential, Some(server)))
        });
        EVENTS.lock().unwrap().clear();
        fail_terminally(&reader, &mut first, &spy);
        let failed = rotorfs_core::broker::TLConnectionBrokerResumeOutcomeTransportFailure as u64;
        assert!(eventually(|| spy.outcome(failed) == 1));
        assert_eq!(spy.outcomes(), 1);
        assert_eq!(spy.credentials(), usize::from(lanes) + 1);
        let logged = || events("share_session_resume_failed");
        assert!(eventually(|| !logged().is_empty()));
        assert_eq!(
            logged(),
            [failure(
                libc::EPROTO,
                "metadata relay aliases an admitted data relay"
            )]
        );
        assert!(reader.failed() && spy.terminal() == 1);
        let primary_peer = received(&primary_peer);
        assert_peer_closed(&primary_peer);
        if lanes != 0 {
            let lane_peer = received(&lane_peer);
            assert_peer_closed(&lane_peer);
        }
        // The resume's poll runs its attempt on the resume queue, so the
        // fence waits until the refusal has scheduled its poll, which the
        // hold keeps from that queue.
        let resume = reader.queue(RESUME_QUEUE);
        resume.fence();
        assert_eq!(polls(&resume), (2, 1), "the refusal's poll is held");
        reader.quiesce();
        drop(received(&hold));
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
/// hello carries neither, nor a link. The Agent lets the folder of the
/// lane the session had go. The resumed session is a telemetry epoch of its
/// own: a fresh page at the kept path, a new inode with a new session ID
/// over zeroed counters, which the reader holds open until invalidation.
pub(crate) fn rebind_replaces_rdma_route_with_tcp() {
    let (directory, page_path) = scratch("t");
    let path = directory.join("t");
    let options = Options::rdma(true);
    let Session {
        reader,
        control,
        folder,
        ..
    } = rdma_session_with(options, files(), Some(&page_path));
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
    assert!(eventually(|| spy.terminal() == 1));
    // The kept directory still holds the interrupted session's page.
    let interrupted_page = fs::metadata(&path).unwrap();
    assert!(eventually(|| !reader.failed()));
    let _resumed = received(&resumed);
    assert_eq!(reader.device_name(), b"authenticated_tcp");
    assert_eq!(reader.generation(), EPOCH_STEP + 1);
    control.assert_closed();
    released(&folder);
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
