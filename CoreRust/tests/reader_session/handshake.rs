//! The handshake's bounds: the server's configuration, the reader's own
//! lane configuration and route, the RDMA device selection, the route proof
//! and a local RDMA setup failure; and the read lanes' admission.
use crate::{
    big_endian::put_u32,
    broker::{Credential, Server, Spy, broker, install},
    core::{Bytes, CLIENT_GID, Name, Options, Reader, Route, SERVER_GID, identity},
    hooks::POLL_MILLISECONDS,
    peer::{
        Control, Lane, TCP_WRITE, assert_peer_closed, config, expect_hello, serve_lane, serve_rdma,
        wait_for_end,
    },
    verbs::{self, Device, ProofFault, set_proof_fault},
};
use rotorfs_core::protocol;
use std::{
    io::Write,
    net::Shutdown,
    os::{fd::IntoRawFd, unix::net::UnixStream},
    sync::{atomic::Ordering, mpsc},
    thread,
    time::Duration,
};

/// The server's side of an RDMA primary's handshake that ends at its
/// answer: the hello on the test route, the configuration, then the end the
/// client leaves when its endpoint cannot be made.
fn serve_configuration(peer: &mut UnixStream, options: Options) {
    let hello = expect_hello(
        peer,
        if options.write {
            protocol::TLShareFlagReadWrite as u64
        } else {
            0
        },
        options.trust,
        options.share,
    );
    assert_eq!(hello[96..112], CLIENT_GID);
    assert_eq!(hello[112..128], SERVER_GID);
    peer.write_all(&config(
        options.trust,
        options.share,
        0,
        false,
        options.write,
    ))
    .unwrap();
    wait_for_end(peer);
}

/// The configuration a share server answers is held to the protocol: its
/// magic, version and status, a share name of 1 to 64 bytes of UTF-8, the
/// slot, depth, retry and acknowledgement values, the share and trust it was
/// asked for, the transport and the write grant asked for. A name of 64
/// bytes is whole, and a leading byte-order mark is part of the name, as in
/// the credential. The reader's own lane count and index and a lane's parent
/// session are checked before any hello is sent.
pub(crate) fn configuration_bounds() {
    for fault in 0..17 {
        let options = Options::tcp(true);
        let mut answer = config(options.trust, options.share, 0, true, true);
        let mut expected = libc::EPROTO;
        match fault {
            0 => put_u32(&mut answer, 0, 0),
            1 => put_u32(&mut answer, 4, 0),
            2 => {
                put_u32(&mut answer, 8, libc::EPERM as u32);
                expected = libc::EPERM;
            }
            3 => put_u32(&mut answer, 32, 0),
            4 => put_u32(&mut answer, 32, 65),
            5 => put_u32(&mut answer, 16, 0),
            6 => put_u32(&mut answer, 20, 0),
            7 => put_u32(&mut answer, 24, 0),
            8 => put_u32(&mut answer, 24, protocol::TLShareMaximumRetries as u32 + 1),
            9 => put_u32(&mut answer, 28, 0),
            10 => answer[124 + 15] ^= 1,
            11 => answer[140 + 15] ^= 1,
            12 => put_u32(&mut answer, 116, protocol::TLShareTransportRDMA),
            13 => answer[52] = 0xff,
            14 => {
                put_u32(&mut answer, 12, 0);
                expected = libc::EROFS;
            }
            15 => {
                answer[52..116].fill(b'x');
                put_u32(&mut answer, 32, 64);
                expected = 0;
            }
            _ => {
                answer[52..57].copy_from_slice(b"\xef\xbb\xbfHi");
                put_u32(&mut answer, 32, 5);
                expected = 0;
            }
        }
        let (client, mut peer) = UnixStream::pair().unwrap();
        peer.write_all(&answer).unwrap();
        let result = Reader::connect(options, client.into_raw_fd());
        expect_hello(&mut peer, TCP_WRITE, options.trust, options.share);
        match result {
            Ok(reader) => {
                assert_eq!(expected, 0, "fault {fault} was accepted");
                let name = if fault == 15 {
                    vec![b'x'; 64]
                } else {
                    b"\xef\xbb\xbfHi".to_vec()
                };
                assert_eq!(reader.share_name(), name);
                assert!(reader.writable());
                reader.quiesce();
            }
            Err((code, _)) => assert_eq!(code, expected, "fault {fault}"),
        }
        assert_peer_closed(&peer);
    }
    for fault in 0..5 {
        let mut options = Options::rdma(false);
        options.lanes = match fault {
            0 => 0,
            1 => protocol::TLShareMaximumReadLanes as u32 + 1,
            _ => 2,
        };
        options.lane = match fault {
            2 => 2,
            3 | 4 => 1,
            _ => 0,
        };
        if fault == 4 {
            options.parent_id = Bytes::of(&[0; 16]);
        }
        let (client, peer) = UnixStream::pair().unwrap();
        // A reader that sent its hello would read the end at once.
        peer.shutdown(Shutdown::Write).unwrap();
        let failure = Reader::connect(options, client.into_raw_fd()).err();
        assert_eq!(
            failure,
            Some((libc::EINVAL, "invalid trust or share identity".to_owned())),
            "fault {fault}"
        );
        // Nothing reached the server, and the reader closed what it was handed.
        assert_peer_closed(&peer);
    }
}

/// An RDMA route is a device and two valid 16-byte GIDs, and authenticated
/// TCP names none: a missing, short, long, zero or multicast GID, a route
/// without a device and a TCP session with an RDMA route are each refused
/// before any hello is sent.
pub(crate) fn invalid_selected_gids() {
    for fault in 0..9 {
        let mut options = Options::rdma(true);
        let mut route = Route::rdma();
        let mut multicast = CLIENT_GID;
        multicast[0] = 0xff;
        match fault {
            0 => route.client = Bytes::ABSENT,
            1 => route.server = Bytes::ABSENT,
            2 => route.client = Bytes::of(&CLIENT_GID[..15]),
            3 => route.server = Bytes::of(&[0; 17]),
            4 => route.client = Bytes::of(&[0; 16]),
            5 => route.server = Bytes::of(&[0; 16]),
            6 => route.device = Name::of(b""),
            7 => route.client = Bytes::of(&multicast),
            _ => options.tcp = true,
        }
        options.route = route;
        let (client, peer) = UnixStream::pair().unwrap();
        peer.shutdown(Shutdown::Write).unwrap();
        let failure = Reader::connect(options, client.into_raw_fd()).err();
        assert_eq!(
            failure,
            Some((libc::EPROTO, "invalid selected RDMA route".to_owned())),
            "fault {fault}"
        );
        assert_peer_closed(&peer);
    }
}

/// The reader's endpoint is made on the one device that has the route's
/// name, an active port and the route's GID, and on no device when another
/// port carries that GID too, whatever its name. Every device opened is
/// closed. A selected device whose protection domain cannot be allocated
/// fails the handshake with EIO; no selection, with ENODEV.
pub(crate) fn selected_device_is_exact_and_unique() {
    for fault in 0..8 {
        let mut devices = [
            Device::new(b"rdma_test", CLIENT_GID),
            Device::new(b"rdma_other", SERVER_GID),
        ];
        for device in &mut devices {
            device.pd_error = libc::ENOMEM;
        }
        match fault {
            1 => devices[0].name = b"rdma_wrong".to_vec(),
            2 => devices[0].gid = SERVER_GID,
            3 => devices[0].active = false,
            _ => {}
        }
        if fault >= 4 {
            devices[1].gid = CLIENT_GID;
        }
        if fault == 5 {
            devices[1].active = false;
        }
        if fault >= 6 {
            devices[0].name = b"rdma_other".to_vec();
            devices[1].name = b"rdma_test".to_vec();
        }
        if fault == 7 {
            devices[0].gid = SERVER_GID;
        }
        verbs::offer(devices.to_vec());
        let options = Options::rdma(true);
        let (client, mut peer) = UnixStream::pair().unwrap();
        let server = thread::spawn(move || serve_configuration(&mut peer, options));
        let failure = Reader::connect(options, client.into_raw_fd()).err();
        server.join().unwrap();
        let endpoints = verbs::recent(2);
        let valid = [0, 5, 7].contains(&fault);
        assert_eq!(
            failure.map(|(code, _)| code),
            Some(if valid { libc::EIO } else { libc::ENODEV }),
            "fault {fault}"
        );
        let selected: Vec<bool> = endpoints.iter().map(|e| e.selected()).collect();
        let expected = match fault {
            0 | 5 => [true, false],
            7 => [false, true],
            _ => [false, false],
        };
        assert_eq!(selected, expected, "fault {fault}");
        let (opened, closed) = endpoints
            .iter()
            .map(|endpoint| endpoint.opens())
            .fold((0, 0), |(o, c), (opened, closed)| (o + opened, c + closed));
        assert_eq!((opened, closed), (2, 2), "fault {fault}");
    }
}

/// The route proof over the selected device: the challenge, the client's
/// proof over its queue pair, the server's echo, the confirmation and the
/// acceptance are each checked, and each failure ends the handshake with
/// its own errno: ENODEV for a device whose GID changed, ENOMEM and ENOSPC
/// for posts that fail before anything else is posted, ECONNRESET for a
/// server that ends the channel while the proof waits, EPROTO for the rest.
pub(crate) fn selected_route_proof() {
    for fault in [
        ProofFault::None,
        ProofFault::WrongLocalGid,
        ProofFault::WrongPeerGid,
        ProofFault::WrongPeerGidIndex,
        ProofFault::WrongChallengeGid,
        ProofFault::ZeroChallengeNonce,
        ProofFault::WrongResponseNonce,
        ProofFault::WrongResponseGid,
        ProofFault::NonzeroPadding,
        ProofFault::WrongReceiveOpcode,
        ProofFault::WrongReceiveId,
        ProofFault::ShortReceive,
        ProofFault::FailedSend,
        ProofFault::WrongAcceptedNonce,
        ProofFault::ClosedControl,
        ProofFault::PostReceiveFailure,
        ProofFault::PostSendFailure,
    ] {
        let options = Options::rdma(true);
        set_proof_fault(fault);
        let (client, mut peer) = UnixStream::pair().unwrap();
        let server = thread::spawn(move || {
            serve_rdma(&mut peer, options, fault);
            // A server that ended its side lets the channel go.
            (fault != ProofFault::ClosedControl).then_some(peer)
        });
        let result = Reader::connect(options, client.into_raw_fd());
        let endpoint = verbs::recent(1)[0];
        let expected = match fault {
            ProofFault::None => 0,
            ProofFault::WrongLocalGid => libc::ENODEV,
            ProofFault::PostReceiveFailure => libc::ENOMEM,
            ProofFault::PostSendFailure => libc::ENOSPC,
            ProofFault::ClosedControl => libc::ECONNRESET,
            _ => libc::EPROTO,
        };
        match result {
            Ok(reader) => {
                assert_eq!(expected, 0, "{fault:?} was accepted");
                reader.quiesce();
            }
            Err((code, _)) => assert_eq!(code, expected, "{fault:?}"),
        }
        let posts = match fault {
            ProofFault::WrongLocalGid
            | ProofFault::WrongPeerGid
            | ProofFault::WrongPeerGidIndex
            | ProofFault::WrongChallengeGid
            | ProofFault::ZeroChallengeNonce
            | ProofFault::PostReceiveFailure => (0, 0),
            ProofFault::PostSendFailure => (1, 0),
            _ => (1, 1),
        };
        assert_eq!(endpoint.proof_posts(), posts, "{fault:?}");
        if let Some(peer) = server.join().unwrap() {
            assert_peer_closed(&peer);
        }
    }
}

/// A local RDMA setup failure, a port that is down or a protection domain
/// that cannot be allocated, ends the connection with its own errno, and
/// the reader asks the broker for no other route.
pub(crate) fn local_rdma_error_does_not_retry() {
    for error in [libc::ENODEV, libc::EIO] {
        let options = Options::rdma(true);
        let spy = install(Spy::new(options.connection));
        let mut device = Device::new(b"rdma_test", CLIENT_GID);
        if error == libc::ENODEV {
            device.active = false;
        } else {
            device.pd_error = libc::EIO;
        }
        verbs::offer(vec![device]);
        let (client, mut peer) = UnixStream::pair().unwrap();
        let server = thread::spawn(move || serve_configuration(&mut peer, options));
        let failure = Reader::connect(options, client.into_raw_fd()).err();
        assert_eq!(failure.map(|(code, _)| code), Some(error));
        server.join().unwrap();
        assert_eq!(spy.credentials(), 0);
        assert_eq!(spy.terminal(), 0);
    }
}

/// A read lane is admitted only with a credential of its primary's share
/// and access, over RDMA, with no lanes of its own, and on a route no other
/// member uses in any part: its device, its client GID or its server GID.
/// The family is published whole or not at all: the first lane, connected
/// before the second is refused, is invalidated with the primary, whose
/// session fails terminally. An empty admission and a second admission are
/// refused without failing anything.
pub(crate) fn lane_admission_is_unique_and_atomic() {
    POLL_MILLISECONDS.store(60_000, Ordering::SeqCst);
    let sockets = [broker().socket("LANE01"), broker().socket("LANE02")];
    for fault in 0..12 {
        let mut options = Options::rdma(false);
        options.lanes = 3;
        let (trust, share) = (options.trust, options.share);
        let lane = |index, status| Lane {
            index,
            count: 3,
            writable: false,
            status,
            fault: ProofFault::None,
        };
        let (client, mut peer) = UnixStream::pair().unwrap();
        let primary = thread::spawn(move || {
            serve_lane(&mut peer, trust, share, lane(0, 0), None);
            peer
        });
        let reader = Reader::connect(options, client.into_raw_fd()).expect("the primary connects");
        let primary = Control::serve(primary.join().unwrap(), Vec::new());
        let mut first = Credential::lane(trust, share, 1);
        first.writable = false;
        let mut second = Credential::lane(trust, share, 2);
        second.writable = false;
        match fault {
            1 => second.client = CLIENT_GID,
            2 => second.server = SERVER_GID,
            3 => second.device = b"rdma_test".to_vec(),
            4 => second.client = first.client,
            5 => second.server = first.server,
            6 => second.device.clone_from(&first.device),
            7 => second.share = identity(b'X'),
            8 => second.writable = true,
            9 => second.tcp = true,
            10 => second.lanes = vec![b"nested".to_vec()],
            _ => {}
        }
        let spy = install(Spy::new(options.connection));
        let (sent, served) = mpsc::channel();
        spy.respond(move |ask| {
            assert!(!ask.write, "a lane asks for the primary's access");
            let index = match ask.socket.as_str() {
                "LANE01" => 1,
                "LANE02" => 2,
                socket => panic!("an unexpected broker socket {socket}"),
            };
            let credential = if index == 1 {
                first.clone()
            } else {
                second.clone()
            };
            // A refused credential's channel is never used.
            let serve = index == 1 || fault == 0 || fault == 11;
            let status = if index == 2 && fault == 11 {
                libc::EACCES as u32
            } else {
                0
            };
            let sent = sent.clone();
            let server: Server = Box::new(move |mut peer: UnixStream| {
                if serve {
                    serve_lane(&mut peer, trust, share, lane(index, status), None);
                }
                sent.send((index, peer)).unwrap();
            });
            Some((credential, Some(server)))
        });
        let refused = reader.admit(&[]).err().map(|(code, _)| code);
        assert_eq!(refused, Some(libc::EINVAL));
        assert!(!reader.failed() && spy.credentials() == 0);
        let result = reader.admit(&sockets);
        assert_eq!(result.is_ok(), fault == 0, "fault {fault}");
        assert_eq!(spy.credentials(), 2);
        let mut peers: Vec<(u8, UnixStream)> = (0..2)
            .map(|_| served.recv_timeout(Duration::from_secs(2)).unwrap())
            .collect();
        peers.sort_by_key(|(index, _)| *index);
        match result {
            Ok(()) => {
                assert!(!reader.failed() && spy.terminal() == 0);
                let again = reader.admit(&sockets).err().map(|(code, _)| code);
                assert_eq!(again, Some(libc::EINVAL));
                assert_eq!(spy.credentials(), 2);
            }
            Err((code, _)) => {
                let expected = if fault == 11 {
                    libc::EACCES
                } else {
                    libc::EPROTO
                };
                assert_eq!(code, expected, "fault {fault}");
                assert!(reader.failed() && spy.terminal() == 1);
                assert_peer_closed(&peers[0].1);
                primary.assert_closed();
            }
        }
        reader.quiesce();
        for (_, peer) in &peers {
            assert_peer_closed(peer);
        }
    }
    POLL_MILLISECONDS.store(20, Ordering::SeqCst);
}
