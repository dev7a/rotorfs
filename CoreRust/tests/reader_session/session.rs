//! The session cases over authenticated TCP: the control watch's failures,
//! the terminal report, and the resume poll with the outcomes it reports,
//! one of them a resume onto a striped RDMA credential.
use crate::{
    agent::Peer,
    big_endian::{put_u32, put_u64, u32_at, u64_at},
    broker::{Credential, SPY, Server, Spy, broker, install},
    core::{EVENTS, Options, Reader, events, failure, identity},
    hooks::{DUP_ERROR, DUP_FAULT, RESUME_QUEUE, Signal, WATCH_QUEUE},
    peer::{
        EPOCH_STEP, FIRST, TCP_WRITE, assert_peer_closed, assert_peer_open, attach,
        await_resume_beats, config, eventually, expect_hello, expect_request, fail_terminally,
        response, resumed_server, tcp_session,
    },
};
use rotorfs_core::protocol;
use std::{
    io::{Read, Write},
    os::{
        fd::{AsRawFd, IntoRawFd},
        unix::net::UnixStream,
    },
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    thread,
    time::Duration,
};

/// A failed duplicate of the control channel during the real primary
/// handshake unwinds the reader and its control owner: errno 0 reads as EIO.
pub(crate) fn watch_installation_failure() {
    for error in [0, libc::EBADF] {
        let options = Options::tcp(false);
        let (client, mut peer) = UnixStream::pair().unwrap();
        peer.write_all(&config(options.trust, options.share, 0, true, false))
            .unwrap();
        DUP_ERROR.store(error, Ordering::SeqCst);
        DUP_FAULT.store(client.as_raw_fd(), Ordering::SeqCst);
        let failure = Reader::connect(options, client.into_raw_fd()).err();
        let code = if error == 0 { libc::EIO } else { error };
        assert_eq!(
            failure,
            Some((code, "could not watch the share control channel".to_owned()))
        );
        assert_eq!(DUP_FAULT.load(Ordering::SeqCst), -1, "the dup was faulted");
        expect_hello(
            &mut peer,
            protocol::TLShareFlagBulkTCP as u64,
            options.trust,
            options.share,
        );
        assert_peer_closed(&peer);
    }
}

/// The whole resume path through the poll: while the broker is unarmed every
/// request is refused and the session stays failed, and the first credential
/// a press makes available rebinds the reader onto authenticated TCP. The
/// resumed session is watched as the first one was, and invalidation ends the
/// poll.
pub(crate) fn resume_poll_is_refused_until_armed() {
    let options = Options::tcp(true);
    let (reader, mut peer) = tcp_session(options);
    assert_eq!(reader.generation(), 1);
    let armed = Arc::new(AtomicBool::new(false));
    let (served, resumed) = mpsc::channel();
    let spy = install(Spy::new(options.connection));
    {
        let armed = Arc::clone(&armed);
        spy.respond(move |ask| {
            assert!(ask.write && ask.socket == "BROKER");
            armed.swap(false, Ordering::SeqCst).then(|| {
                let credential = Credential::tcp(options.trust, options.share, b"Test");
                let config = config(options.trust, options.share, 0, true, true);
                let server = resumed_server(
                    TCP_WRITE,
                    options.trust,
                    options.share,
                    config,
                    served.clone(),
                );
                (credential, Some(server))
            })
        });
    }
    fail_terminally(&reader, &mut peer, &spy);
    // Asking is all an unarmed broker allows, and it changes nothing.
    assert!(eventually(2.0, || spy.credentials() >= 3));
    assert!(reader.failed());
    assert_eq!(reader.generation(), 1);
    // Nothing was handed over, so there is nothing to answer for.
    assert_eq!(spy.outcomes(), 0);

    armed.store(true, Ordering::SeqCst);
    assert!(eventually(2.0, || !reader.failed()));
    let resumed_peer = resumed
        .recv_timeout(Duration::from_secs(2))
        .expect("the credential's server was served");
    // A new session: a new epoch over the server's restarted counter, on the
    // transport the credential named.
    assert_eq!(reader.generation(), EPOCH_STEP + 1);
    assert_eq!(reader.device_name(), b"authenticated_tcp");
    assert_eq!(reader.share_name(), b"Test");
    assert!(reader.writable());
    // The resuming session is told, once, that the rebind took.
    let resumed_outcome = rotorfs_core::broker::TLConnectionBrokerResumeOutcomeResumed as u64;
    assert!(eventually(2.0, || spy.outcome(resumed_outcome) == 1));
    assert_eq!(spy.outcomes(), 1);
    // The resumed session ended the poll: nothing asks again.
    let resume = reader.queue(RESUME_QUEUE);
    resume.fence();
    let at_resume = spy.credentials();
    await_resume_beats(&resume);
    assert_eq!(spy.credentials(), at_resume);
    assert_eq!(spy.outcomes(), 1);
    // The failed session's channel was closed by its own cleanup.
    assert_peer_closed(&peer);

    // The resumed session is watched exactly as the first one was: its
    // channel ends while nothing is in flight, and the reader fails and goes
    // back to asking without an operation to find it.
    let before_second_loss = spy.credentials();
    resumed_peer.shutdown(std::net::Shutdown::Both).unwrap();
    drop(resumed_peer);
    assert!(eventually(2.0, || reader.failed()));
    assert!(eventually(2.0, || spy.credentials() > before_second_loss));
    assert_eq!(spy.outcomes(), 1);

    // Invalidating the reader, which is what an unmount does, ends the poll.
    reader.invalidate();
    resume.fence();
    let at_invalidate = spy.credentials();
    await_resume_beats(&resume);
    assert_eq!(spy.credentials(), at_invalidate);
}

/// A rebind the peer refuses is answered too, with the reason the resuming
/// session words on the row: the credential naming another share, and a
/// share downgraded to read-only. Neither clears the failure, so the poll
/// goes on, and the credential that finally takes is reported exactly once,
/// after the refusals.
pub(crate) fn resume_poll_reports_every_refusal() {
    let options = Options::tcp(true);
    let (reader, mut peer) = tcp_session(options);
    let spy = install(Spy::new(options.connection));
    let (served, resumed) = mpsc::channel();
    let mut handed = 0;
    spy.respond(move |_| {
        let (trust, share) = (options.trust, options.share);
        handed += 1;
        Some(match handed {
            // Another share behind the same connection: refused before the
            // channel is used.
            1 => (Credential::tcp(trust, identity(b'X'), b"Test"), None),
            2 => (
                Credential::tcp(trust, share, b"Test"),
                Some(resumed_server(
                    TCP_WRITE,
                    trust,
                    share,
                    config(trust, share, 0, true, false),
                    served.clone(),
                )),
            ),
            _ => (
                Credential::tcp(trust, share, b"Test"),
                Some(resumed_server(
                    TCP_WRITE,
                    trust,
                    share,
                    config(trust, share, 0, true, true),
                    served.clone(),
                )),
            ),
        })
    });
    fail_terminally(&reader, &mut peer, &spy);
    assert!(eventually(5.0, || !reader.failed()));
    assert!(eventually(2.0, || spy.outcomes() >= 3));
    assert_eq!(
        spy.outcome(rotorfs_core::broker::TLConnectionBrokerResumeOutcomeIdentityMismatch as u64),
        1
    );
    assert_eq!(
        spy.outcome(rotorfs_core::broker::TLConnectionBrokerResumeOutcomeReadOnlyDowngrade as u64),
        1
    );
    assert_eq!(
        spy.outcome(rotorfs_core::broker::TLConnectionBrokerResumeOutcomeTransportFailure as u64),
        0
    );
    assert_eq!(
        spy.outcome(rotorfs_core::broker::TLConnectionBrokerResumeOutcomeResumed as u64),
        1
    );
    assert_eq!(spy.outcomes(), 3);
    // The refusals left the mounted volume as it was, and the credential
    // that took gave it the route it named.
    assert_eq!(reader.share_name(), b"Test");
    assert!(reader.writable());
    assert_eq!(reader.device_name(), b"authenticated_tcp");
    let read_only = resumed.recv_timeout(Duration::from_secs(2)).unwrap();
    assert_peer_closed(&read_only);
    let _writable = resumed.recv_timeout(Duration::from_secs(2)).unwrap();
    reader.quiesce();
}

/// The poll asks the broker outside the reader's monitor and holds the
/// native owner through the request: invalidation finishes while the
/// request is held, and the owner goes only once the poll returns.
pub(crate) fn broker_poll_holds_no_monitor() {
    let options = Options::tcp(true);
    let (reader, mut peer) = tcp_session(options);
    let weak = Arc::new(reader.weak());
    let polling = reader.queue(RESUME_QUEUE);
    let spy = install(Spy::new(options.connection));
    let entered = Arc::new(Signal::new());
    let proceed = Arc::new(Signal::new());
    {
        let (entered, proceed, weak) = (
            Arc::clone(&entered),
            Arc::clone(&proceed),
            Arc::clone(&weak),
        );
        spy.respond(move |_| {
            entered.signal();
            assert!(proceed.wait(3.0));
            // The poll holds the owner after the case released it.
            assert!(weak.alive());
            Some((Credential::tcp(options.trust, options.share, b"Test"), None))
        });
    }
    fail_terminally(&reader, &mut peer, &spy);
    assert!(entered.wait(2.0));
    let stopped = Arc::new(Signal::new());
    let reader = Arc::new(reader);
    let invalidating = {
        let (reader, stopped) = (Arc::clone(&reader), Arc::clone(&stopped));
        thread::spawn(move || {
            reader.invalidate();
            stopped.signal();
        })
    };
    // Invalidation finishes before the pending broker request is released.
    assert!(stopped.wait(2.0));
    invalidating.join().unwrap();
    drop(Arc::into_inner(reader).expect("the case holds the last reference"));
    proceed.signal();
    polling.fence();
    assert!(!weak.alive(), "the owner went once the poll returned");
    assert_eq!(spy.terminal(), 1);
    assert_eq!(spy.outcomes(), 1);
    assert_eq!(
        spy.outcome(rotorfs_core::broker::TLConnectionBrokerResumeOutcomeTransportFailure as u64),
        1
    );
    assert_peer_closed(&peer);
}

/// The loss no operation is there to find: the relay ends while the volume
/// is idle. The session fails on that alone, without claiming an
/// authenticated termination to the broker, and starts polling.
pub(crate) fn idle_relay_end_fails_the_session() {
    let options = Options::tcp(true);
    let (reader, peer) = tcp_session(options);
    let spy = install(Spy::new(options.connection));
    assert!(!reader.failed());
    drop(peer);
    assert!(eventually(2.0, || reader.failed()));
    assert_eq!(spy.terminal(), 0);
    assert_eq!(spy.outcomes(), 0);
    // And it is polling: a Reconnect finds a module already asking.
    assert!(eventually(2.0, || spy.credentials() >= 2));
    // The watch went with the session: no delayed handler relabels the same
    // hang-up as a terminal report.
    thread::sleep(Duration::from_millis(100));
    assert_eq!(spy.terminal(), 0);
    let resume = reader.queue(RESUME_QUEUE);
    reader.invalidate();
    resume.fence();
    let at_invalidate = spy.credentials();
    await_resume_beats(&resume);
    assert_eq!(spy.credentials(), at_invalidate);
    assert_eq!(spy.terminal(), 0);
}

/// A loss that arrives while an operation runs is that operation's to find:
/// its own read reaches the end of the channel and fails the session, with
/// the transport's errno. The watch adds nothing: no report, and no peek
/// that could take a byte the operation was owed.
pub(crate) fn in_flight_relay_end_fails_through_the_operation() {
    let options = Options::tcp(true);
    let (reader, mut peer) = tcp_session(options);
    let spy = install(Spy::new(options.connection));
    let server = thread::spawn(move || {
        expect_request(&mut peer, protocol::TLShareOperationLookup as u64);
    });
    let result = reader.stat(b"/file");
    assert_eq!(result.failure.map(|(code, _)| code), Some(libc::ECONNRESET));
    assert!(reader.failed());
    server.join().unwrap();
    // The watch saw the same end of file on a failed session. A handler
    // that can still run is one its queue already holds.
    reader.queue(WATCH_QUEUE).fence();
    assert_eq!(spy.terminal(), 0);
    assert_eq!(spy.outcomes(), 0);
    reader.quiesce();
    assert_eq!(spy.terminal(), 0);
}

/// The share protocol is strictly paired: a byte that arrives while nothing
/// is in flight is a channel whose framing can no longer be trusted. The
/// watch fails the session terminally, and its report reaches the broker
/// while the relay is still open, before cleanup closes it.
pub(crate) fn unsolicited_idle_bytes_fail_the_session() {
    let options = Options::tcp(true);
    let (reader, mut peer) = tcp_session(options);
    let observed = peer.try_clone().unwrap().into_raw_fd();
    let mut spy = Spy::new(options.connection);
    spy.observer = Some(Box::new(move || assert_peer_open(observed)));
    let spy = install(spy);
    peer.write_all(&[0x7f]).unwrap();
    // The report, not the flag, is what the wait watches.
    assert!(eventually(2.0, || spy.terminal() == 1));
    assert!(reader.failed());
    assert_eq!(spy.outcomes(), 0);
    // The session ends by its own cleanup, so its peer reads the end.
    assert_peer_closed(&peer);
    let resume = reader.queue(RESUME_QUEUE);
    reader.invalidate();
    resume.fence();
    let at_invalidate = spy.credentials();
    await_resume_beats(&resume);
    assert_eq!(spy.credentials(), at_invalidate);
    assert_eq!(spy.terminal(), 1);
    // SAFETY: the duplicate this case made for the observer.
    unsafe { libc::close(observed) };
}

/// A credential that names another share, share identity or trust cannot
/// move a mounted volume onto it. The refusal comes before the channel is
/// used, nothing is torn down, and the epoch is the one the mount started in.
pub(crate) fn rebind_refuses_foreign_identity() {
    for fault in 0..3 {
        let options = Options::tcp(true);
        let (reader, mut peer) = tcp_session(options);
        let spy = install(Spy::new(options.connection));
        let mut handed = false;
        spy.respond(move |_| {
            (!std::mem::replace(&mut handed, true)).then(|| {
                let credential = Credential::tcp(
                    if fault == 0 {
                        options.trust
                    } else {
                        identity(b'X')
                    },
                    if fault == 1 {
                        options.share
                    } else {
                        identity(b'Y')
                    },
                    if fault == 2 { b"Test" } else { b"Else" },
                );
                (credential, None)
            })
        });
        EVENTS.lock().unwrap().clear();
        fail_terminally(&reader, &mut peer, &spy);
        let mismatch = rotorfs_core::broker::TLConnectionBrokerResumeOutcomeIdentityMismatch as u64;
        assert!(eventually(2.0, || spy.outcome(mismatch) == 1));
        assert_eq!(spy.outcomes(), 1);
        // The attempt logs its failure after it answered the broker.
        let failed = || events("share_session_resume_failed");
        assert!(eventually(2.0, || !failed().is_empty()));
        assert_eq!(
            failed(),
            [failure(
                libc::EPERM,
                "the credential names a different share"
            )]
        );
        assert!(reader.failed());
        assert_eq!(reader.share_name(), b"Test");
        assert_eq!(reader.generation(), 1);
        reader.quiesce();
    }
}

/// A share the peer has downgraded to read-only refuses the resume rather
/// than serving a volume the kernel believes is writable: the resume asks
/// for the intent the mount was made with. The refusal comes from inside the
/// handshake, past the epoch step and the resumed server's first generation,
/// and both are put back. A striped RDMA credential's lane attaches to the
/// Agent's link first, and the server's answer on that link grants no write.
pub(crate) fn rebind_refuses_read_only_downgrade() {
    for striped in [false, true] {
        let options = Options::tcp(true);
        let (reader, mut peer) = tcp_session(options);
        assert!(reader.writable());
        let spy = install(Spy::new(options.connection));
        let (served, resumed) = mpsc::channel();
        let mut handed = false;
        let lane = broker().socket("LANE01");
        spy.respond(move |_| {
            (!std::mem::replace(&mut handed, true)).then(|| {
                let (trust, share) = (options.trust, options.share);
                let mut credential = if striped {
                    Credential::rdma(trust, share, b"Test")
                } else {
                    Credential::tcp(trust, share, b"Test")
                };
                if striped {
                    credential.lanes = vec![lane.clone()];
                }
                // The credential itself offers a read-only session; the
                // mount's own intent is what travels in the hello.
                credential.writable = false;
                if !striped {
                    let flags = protocol::TLShareFlagReadWrite | protocol::TLShareFlagBulkTCP;
                    let config = config(trust, share, 0, true, false);
                    let server = resumed_server(flags as u64, trust, share, config, served.clone());
                    return (credential, Some(server));
                }
                // The Agent attaches the lane before it hands over the
                // credential, and the server answers the lane's hello on
                // that link, with a channel and no write grant.
                let folder = attach(Peer::new(), trust, share, &credential.route());
                let link = folder.region().link;
                credential.folder = Some(folder);
                let served = served.clone();
                let server: Server = Box::new(move |mut peer: UnixStream| {
                    let mut hello = [0u8; size_of::<protocol::TLShareHelloWire>()];
                    peer.read_exact(&mut hello).unwrap();
                    let flags = protocol::TLShareFlagReadWrite
                        | protocol::TLShareFlagStripedRead
                        | protocol::TLShareFlagAttach;
                    assert_eq!(u32_at(&hello, 8) as u64, flags as u64);
                    assert_eq!(hello[128..144], link);
                    let mut answer = config(trust, share, 0, false, false);
                    put_u32(&mut answer, 120, FIRST);
                    answer[36..52].copy_from_slice(&link);
                    peer.write_all(&answer).unwrap();
                    let _ = served.send(peer);
                });
                (credential, Some(server))
            })
        });
        EVENTS.lock().unwrap().clear();
        fail_terminally(&reader, &mut peer, &spy);
        let downgrade =
            rotorfs_core::broker::TLConnectionBrokerResumeOutcomeReadOnlyDowngrade as u64;
        assert!(eventually(2.0, || spy.outcome(downgrade) == 1));
        assert_eq!(spy.outcomes(), 1);
        let failed = || events("share_session_resume_failed");
        assert!(eventually(2.0, || !failed().is_empty()));
        assert_eq!(
            failed(),
            [failure(libc::EROFS, "share did not grant write access")]
        );
        assert!(reader.failed());
        // The mounted volume keeps the write grant it was mounted with, and
        // the verifiers the kernel holds stay current.
        assert!(reader.writable());
        assert_eq!(reader.generation(), 1);
        let credential_peer = resumed.recv_timeout(Duration::from_secs(2)).unwrap();
        assert_peer_closed(&credential_peer);
        reader.quiesce();
    }
}

/// A resumed session steps the verifier epoch: a listing verifier from
/// before the resume is refused without reaching the wire, and the current
/// one reaches it as the server's own counter.
pub(crate) fn resumed_generation_makes_old_verifiers_stale() {
    let options = Options::tcp(true);
    let (reader, mut peer) = tcp_session(options);
    let spy = install(Spy::new(options.connection));
    let stale = reader.generation();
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
    fail_terminally(&reader, &mut peer, &spy);
    assert!(eventually(2.0, || !reader.failed()));
    let mut server = resumed.recv_timeout(Duration::from_secs(2)).unwrap();
    assert_eq!(reader.generation(), EPOCH_STEP + 1);
    let listed = thread::spawn(move || {
        let request = expect_request(&mut server, protocol::TLShareOperationList as u64);
        // The verifier the server receives is its own counter.
        assert_eq!(u64_at(&request, 32), 1);
        let mut answer = response(&request);
        put_u64(&mut answer, 32, 4);
        put_u32(&mut answer, 12, protocol::TLShareItemTypeDirectory as u32);
        put_u64(&mut answer, 64, 123);
        server.write_all(&answer).unwrap();
        server
    });
    let refused = reader.list(b"", stale);
    assert_eq!(refused.failure.map(|(code, _)| code), Some(libc::ESTALE));
    let current = reader.list(b"", reader.generation());
    assert!(current.failure.is_none() && current.records.is_empty());
    assert_eq!(current.generation, EPOCH_STEP + 4);
    assert_eq!(reader.generation(), EPOCH_STEP + 4);
    let _server = listed.join().unwrap();
    reader.quiesce();
}

/// A resume drops the handles the dead session owned, and a reopen by path
/// reports the identity the server opened now, never the one the
/// interrupted session's open reported.
pub(crate) fn reopen_after_resume_reports_the_servers_item_id() {
    let options = Options::tcp(true);
    let (reader, mut peer) = tcp_session(options);
    let open = |peer: &mut UnixStream, handle: u64, item: u64| {
        let request = expect_request(peer, protocol::TLShareOperationOpen as u64);
        let mut answer = response(&request);
        put_u64(&mut answer, 24, handle);
        put_u32(&mut answer, 12, protocol::TLShareItemTypeFile as u32);
        put_u64(&mut answer, 64, item);
        peer.write_all(&answer).unwrap();
    };
    let interrupted = thread::scope(|scope| {
        scope.spawn(|| open(&mut peer, 11, 4242));
        reader.open(b"/file", true)
    });
    assert!(interrupted.failure.is_none() && interrupted.handle == 11);
    assert_eq!(u64_at(&interrupted.records[0], 64), 4242);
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
    fail_terminally(&reader, &mut peer, &spy);
    assert!(eventually(2.0, || !reader.failed()));
    let mut server = resumed.recv_timeout(Duration::from_secs(2)).unwrap();
    let replacement = thread::scope(|scope| {
        scope.spawn(|| open(&mut server, 12, 9797));
        reader.open(b"/file", true)
    });
    assert!(replacement.failure.is_none() && replacement.handle == 12);
    assert_eq!(u64_at(&replacement.records[0], 64), 9797);
    reader.quiesce();
}

/// A resume checks the mounted case behavior before it publishes the
/// session: a server whose StatFS reports another behavior is refused, and
/// so is one that refuses the StatFS, whose errno the attempt logs in the
/// words an operation's refusal gets. A refusal is not a second terminal
/// transition.
pub(crate) fn resume_checks_mounted_case_format() {
    let refused = protocol::TLShareCaseInsensitivePreserving as u32 + 1;
    for format in 0..=refused {
        let options = Options::tcp(true);
        let (reader, mut peer) = tcp_session(options);
        let sampled = thread::scope(|scope| {
            scope.spawn(|| {
                let request = expect_request(&mut peer, protocol::TLShareOperationStatFS as u64);
                let mut answer = response(&request);
                put_u32(&mut answer, 80, protocol::TLShareCaseSensitive as u32);
                peer.write_all(&answer).unwrap();
            });
            reader.statfs()
        });
        assert!(sampled.failure.is_none());
        assert_eq!(reader.case_format(), protocol::TLShareCaseSensitive as u32);
        let generation = reader.generation();
        let spy = install(Spy::new(options.connection));
        let reader = Arc::new(reader);
        let (served, resumed) = mpsc::channel();
        let mut handed = false;
        {
            let checking = Arc::clone(&reader);
            spy.respond(move |_| {
                let (trust, share) = (options.trust, options.share);
                let served = served.clone();
                let checking = Arc::clone(&checking);
                (!std::mem::replace(&mut handed, true)).then(|| {
                    let config = config(trust, share, 0, true, true);
                    let server: Server = Box::new(move |mut peer: UnixStream| {
                        peer.write_all(&config).unwrap();
                        expect_hello(&mut peer, TCP_WRITE, trust, share);
                        let request =
                            expect_request(&mut peer, protocol::TLShareOperationStatFS as u64);
                        // The resume publishes no live session before this answer.
                        assert!(checking.failed());
                        let mut answer = response(&request);
                        if format == refused {
                            put_u32(&mut answer, 8, libc::EACCES as u32);
                        } else {
                            put_u32(&mut answer, 80, format);
                        }
                        peer.write_all(&answer).unwrap();
                        let _ = served.send(peer);
                    });
                    (Credential::tcp(trust, share, b"Test"), Some(server))
                })
            });
        }
        EVENTS.lock().unwrap().clear();
        fail_terminally(&reader, &mut peer, &spy);
        let took = format == protocol::TLShareCaseSensitive as u32;
        let outcome = if took {
            rotorfs_core::broker::TLConnectionBrokerResumeOutcomeResumed
        } else {
            rotorfs_core::broker::TLConnectionBrokerResumeOutcomeTransportFailure
        };
        assert!(eventually(2.0, || spy.outcome(outcome as u64) == 1));
        assert_eq!(spy.outcomes(), 1);
        assert_eq!(reader.failed(), !took);
        assert_eq!(reader.case_format(), protocol::TLShareCaseSensitive as u32);
        if took {
            assert!(reader.generation() > generation);
        } else {
            assert_eq!(reader.generation(), generation);
        }
        let _server = resumed.recv_timeout(Duration::from_secs(2)).unwrap();
        if format == refused {
            let failed = || events("share_session_resume_failed");
            assert!(eventually(2.0, || !failed().is_empty()));
            assert_eq!(
                failed(),
                [failure(
                    libc::EACCES,
                    "share operation failed: Permission denied"
                )]
            );
        }
        // A refusal is not a second terminal transition.
        assert_eq!(spy.terminal(), 1);
        reader.quiesce();
        // The responder holds the reader until the spy goes.
        *SPY.lock().unwrap() = None;
        drop(spy);
    }
}
