//! The handshake's bounds: the server's configuration, the reader's own
//! lane configuration and route, and an RDMA lane whose credential names no
//! region; the link watcher a lane's handshake starts; and the read lanes'
//! and the write lanes' admission.
use crate::{
    agent::{Folder, Route, retire_link},
    big_endian::put_u32,
    broker::{Credential, Server, Spy, broker, install},
    core::{Bytes, CLIENT_GID, Name, Options, Reader, Region, SERVER_GID, identity},
    hooks::{RESUME_QUEUE, hold_polls, polls},
    peer::{
        FIRST, Lane, Session, TCP_WRITE, admit, admit_writer, assert_peer_closed, attach, config,
        expect_hello, rdma_session, received, released,
    },
    verbs,
};
use rotorfs_core::protocol;
use std::{
    io::Write,
    net::Shutdown,
    os::{fd::IntoRawFd, unix::net::UnixStream},
    sync::mpsc,
};

/// The configuration a share server answers is held to the protocol: its
/// magic, version and status, a share name of 1 to 64 bytes of UTF-8, the
/// slot, depth, retry and acknowledgement values, the share and trust it was
/// asked for, the transport and the write grant asked for, and neither a
/// channel nor a link ID for a TCP session. The slot and depth are the TCP
/// frame's for a TCP session, which does not take the cell's length or its
/// receive depth; an RDMA lane's answers are held to theirs in
/// attach::attach_that_is_not_bound_fails_the_handshake. A name of 64
/// bytes is whole, and a leading byte-order mark is part of the name, as in
/// the credential. The reader's own lane count and index and a lane's parent
/// session are checked before any hello is sent.
pub(crate) fn configuration_bounds() {
    for fault in 0..21 {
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
            16 => {
                answer[52..57].copy_from_slice(b"\xef\xbb\xbfHi");
                put_u32(&mut answer, 32, 5);
                expected = 0;
            }
            17 => put_u32(&mut answer, 120, 1),
            18 => put_u32(&mut answer, 16, protocol::TLShareCellBytes as u32),
            19 => put_u32(&mut answer, 20, protocol::TLShareCellReceiveDepth as u32),
            _ => answer[36 + 15] = 1,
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
        let mut route = options.route;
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

/// A lane's handshake starts the link watcher of the process it runs in,
/// before it maps its region or sends anything. In the extension that is
/// the only thing that starts one: the links, whose queue pairs register
/// with the Agent's watcher, are in another process. This case stands for
/// that process. It runs before any other case, while this binary's part
/// of the Agent has made no link, so nothing has started the watcher yet;
/// the lane's region names no shared memory object, so its handshake fails
/// before its hello and no link is made for it either.
///
/// The watcher the handshake started is armed: IOKit's report that a
/// device's peer interface ended reaches it, and it notes the device, with
/// no queue pair to fence. That note is what a session over more than one
/// link reads once it failed, to tell a pulled cable, with another left to
/// carry the folder, from any other failure
/// (writes::lost_lane_link_polls_at_the_handover_pace).
pub(crate) fn lane_handshake_starts_the_link_watcher() {
    assert!(
        crate::iokit_hooks::notification().is_none(),
        "this case runs first: a link, which the Agent's part of this binary \
         makes for any RDMA lane that attaches, starts the watcher too"
    );
    let mut options = Options::rdma(false);
    let mut region = Region {
        name: [0; 32],
        bytes: 1 << 20,
        link: [0x4c; 16],
    };
    region.name[..8].copy_from_slice(b"rfs.none");
    options.route.region = region;
    let lists = verbs::lists();
    let (client, peer) = UnixStream::pair().unwrap();
    // A reader that sent its hello would read the end at once.
    peer.shutdown(Shutdown::Write).unwrap();
    let failure = Reader::connect(options, client.into_raw_fd()).err();
    assert_eq!(
        failure,
        Some((libc::ENOENT, "shared lane region is unavailable".to_owned()))
    );
    assert_peer_closed(&peer);
    assert_eq!(verbs::lists(), lists, "no device was opened");
    let started = crate::iokit_hooks::notification().expect("the handshake started the watcher");
    assert_eq!(started.kind.as_bytes(), b"IOServiceTerminate");
    assert_eq!(
        started.class.as_bytes(),
        b"AppleThunderboltRDMAPeerInterface"
    );
    assert!(started.queued && started.drained);
    // The device the lane's route names loses its peer. Nothing in this
    // process registered a queue pair there.
    crate::iokit_hooks::interface(b"rdma_test", 7);
    assert_eq!(crate::iokit_hooks::end(Some(7)), 0);
    let lines = crate::iokit_hooks::logged("event=link_lost device=rdma_test lanes=0 ");
    assert_eq!(lines.len(), 1, "the watcher noted the device's loss");
}

/// An RDMA lane attaches to the Agent's link, which its credential names
/// with the region the two share. A lane whose route names no region, or a
/// region with no link's ID, is refused (EPROTO) before anything is sent on
/// its control channel, and no device is opened for it: a primary, whose
/// route native holds, which asks the broker for nothing and reports
/// nothing, and an admitted lane, whose route is its credential's. The
/// lane's refusal fails the admission and, with it, the primary's session.
pub(crate) fn lane_without_a_region_is_refused() {
    let resume_polls = hold_polls();
    let refusal = (libc::EPROTO, "invalid shared lane region".to_owned());
    let mut options = Options::rdma(true);
    options.lanes = 2;
    let (trust, share) = (options.trust, options.share);
    let primary = rdma_session(options, Vec::new());
    let spy = install(Spy::new(options.connection));
    let lists = verbs::lists();
    // The primary's own region, with no link's ID.
    let mut unlinked = primary.folder.region();
    unlinked.link = [0; 16];
    for region in [Region::NONE, unlinked] {
        let mut regionless = Options::rdma(true);
        regionless.route.region = region;
        let (client, peer) = UnixStream::pair().unwrap();
        // A reader that sent its hello would read the end at once.
        peer.shutdown(Shutdown::Write).unwrap();
        let failure = Reader::connect(regionless, client.into_raw_fd()).err();
        assert_eq!(failure, Some(refusal.clone()));
        // Nothing reached the server, and the reader closed what it was
        // handed.
        assert_peer_closed(&peer);
    }
    assert_eq!((spy.credentials(), spy.terminal()), (0, 0));
    // A lane's credential that names no region: the Agent attached nothing
    // for it.
    let (sent, served) = mpsc::channel();
    spy.respond(move |ask| {
        assert_eq!(ask.socket, "LANE01");
        let mut credential = Credential::lane(trust, share, 1);
        credential.folder = None;
        let sent = sent.clone();
        let server: Server = Box::new(move |peer: UnixStream| sent.send(peer).unwrap());
        Some((credential, Some(server)))
    });
    let failure = primary.reader.admit(&[broker().socket("LANE01")]).err();
    assert_eq!(failure, Some(refusal));
    let lane = received(&served);
    assert_peer_closed(&lane);
    assert_eq!(verbs::lists(), lists, "no device was opened");
    assert!(primary.reader.failed());
    assert_eq!((spy.credentials(), spy.terminal()), (1, 1));
    primary.reader.quiesce();
    assert_eq!(
        polls(&primary.reader.queue(RESUME_QUEUE)),
        (1, 0),
        "the failure's resume poll is held"
    );
    primary.control.assert_closed();
    released(&primary.folder);
    drop(resume_polls);
}

/// A read lane is admitted only with a credential of its primary's share
/// and access, over RDMA, with no lanes of its own, and on a route no other
/// member uses in any part: its device, its client GID or its server GID.
/// Each lane the family takes attaches to a link over its own route.
/// The family is published whole or not at all: the first lane, connected
/// before the second is refused, is invalidated with the primary, whose
/// session fails terminally. An empty admission and a second admission are
/// refused without failing anything.
pub(crate) fn lane_admission_is_unique_and_atomic() {
    let resume_polls = hold_polls();
    let sockets = [broker().socket("LANE01"), broker().socket("LANE02")];
    for fault in 0..12 {
        let mut options = Options::rdma(false);
        options.lanes = 3;
        let (trust, share) = (options.trust, options.share);
        let lane = |index, status| Lane {
            status,
            ..Lane::of(index, 3, false)
        };
        let Session {
            reader,
            control: primary,
            peer,
            ..
        } = rdma_session(options, Vec::new());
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
            let mut credential = if index == 1 {
                first.clone()
            } else {
                second.clone()
            };
            // A refused credential's channel is never used, and its lane
            // attaches nothing.
            let serve = index == 1 || fault == 0 || fault == 11;
            let folder = serve.then(|| attach(peer, trust, share, &credential.route()));
            credential.folder.clone_from(&folder);
            let status = if index == 2 && fault == 11 {
                libc::EACCES as u32
            } else {
                0
            };
            let sent = sent.clone();
            let server: Server = Box::new(move |mut peer: UnixStream| {
                if let Some(folder) = &folder {
                    admit(&mut peer, trust, share, lane(index, status), folder);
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
        let mut peers: Vec<(u8, UnixStream)> = (0..2).map(|_| received(&served)).collect();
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
        let failed = usize::from(fault != 0);
        assert_eq!(
            polls(&reader.queue(RESUME_QUEUE)),
            (failed, 0),
            "fault {fault}"
        );
        for (_, peer) in &peers {
            assert_peer_closed(peer);
        }
        if fault == 11 {
            // The refused lane bound no channel, so its link did not go
            // with its folder.
            retire_link(peer, &Route::lane(2), trust, share);
        }
    }
    drop(resume_polls);
}

/// A session that writes admits a write lane beside its read lane, on that
/// read lane's link: the lane asks the broker for a credential of its own
/// with write access, the Agent attaches its folder to the link its read
/// lane's route made, and its hello names that link, its place among the
/// read lanes and its session. Its relay passes it the bell alone, and it
/// maps no slab. A credential of another share, with no write access, over
/// TCP, with lanes or write lanes of its own, over another route or on
/// another link is refused (EPROTO) before anything is sent for it, and a
/// lane the server refuses fails with the server's status: each fails the
/// primary's session terminally. A second admission is refused and fails
/// nothing, and so does none at all. A reader that does not write connects
/// none and asks for nothing.
pub(crate) fn write_lane_admission_is_on_its_read_lanes_link() {
    let resume_polls = hold_polls();
    let sockets = [broker().socket("WRITE0")];
    {
        let options = Options::rdma(false);
        let reading = rdma_session(options, Vec::new());
        let spy = install(Spy::new(options.connection));
        let admitted = reading.reader.admit_writers(&sockets);
        assert_eq!(admitted, Ok(()), "a reader that does not write");
        assert_eq!((spy.credentials(), spy.terminal()), (0, 0));
        reading.finish();
    }
    for fault in 0..10 {
        let options = Options::rdma(true);
        let (trust, share) = (options.trust, options.share);
        let Session {
            reader,
            control: primary,
            folder: read_folder,
            peer,
            ..
        } = rdma_session(options, Vec::new());
        let mut credential = Credential::rdma(trust, share, b"Test");
        match fault {
            1 => credential.device = b"rdma_en8".to_vec(),
            2 => credential.client = [0x33; 16],
            3 => credential.server = [0x44; 16],
            4 => credential.share = identity(b'X'),
            5 => credential.writable = false,
            6 => credential.tcp = true,
            7 => credential.lanes = vec![b"nested".to_vec()],
            _ => {}
        }
        let spy = install(Spy::new(options.connection));
        let (sent, served) = mpsc::channel();
        spy.respond(move |ask| {
            assert_eq!(ask.socket, "WRITE0");
            assert!(ask.write, "a write lane asks for write access");
            let mut credential = credential.clone();
            // A refused credential's channel is never used, and its lane
            // attaches nothing. One fault's folder is on another link.
            let folder = match fault {
                0 | 9 => Some(
                    Folder::attach_writer(peer, &Route::lane(0), trust, share)
                        .expect("the write lane's folder attaches"),
                ),
                8 => Some(attach(peer, trust, share, &Route::lane(1))),
                _ => None,
            };
            credential.folder.clone_from(&folder);
            let lane = Lane {
                status: if fault == 9 { libc::EACCES as u32 } else { 0 },
                ..Lane::writer(0, 1)
            };
            let sent = sent.clone();
            let server: Server = Box::new(move |mut peer: UnixStream| {
                if let Some(folder) = folder.as_ref().filter(|_| fault != 8) {
                    // The next number the server draws for the link.
                    admit_writer(&mut peer, trust, share, lane, folder, FIRST + 2);
                }
                sent.send((peer, folder)).unwrap();
            });
            Some((credential, Some(server)))
        });
        assert_eq!(reader.admit_writers(&[]), Ok(()), "a session with none");
        assert!(!reader.failed() && spy.credentials() == 0);
        let result = reader.admit_writers(&sockets);
        assert_eq!(result.is_ok(), fault == 0, "fault {fault}: {result:?}");
        assert_eq!(spy.credentials(), 1);
        let (lane_peer, folder) = received(&served);
        match result {
            Ok(()) => {
                let folder = folder.as_ref().unwrap();
                assert!(!reader.failed() && spy.terminal() == 0);
                // The write lane is on its read lane's link, which its
                // attach did not make, and the Agent bound its channel.
                assert!(folder.endpoint().is_none());
                assert_eq!(folder.region().link, read_folder.region().link);
                assert!(!folder.named());
                let writers = Reader::admitted(1);
                assert!(writers[0].writable() && !writers[0].failed());
                assert_eq!(writers[0].device_name(), b"rdma_test");
                let again = reader.admit_writers(&sockets).err().map(|(code, _)| code);
                assert_eq!(again, Some(libc::EINVAL));
                assert!(!reader.failed() && spy.credentials() == 1);
            }
            Err((code, _)) => {
                let expected = if fault == 9 {
                    libc::EACCES
                } else {
                    libc::EPROTO
                };
                assert_eq!(code, expected, "fault {fault}");
                assert!(reader.failed() && spy.terminal() == 1);
            }
        }
        reader.quiesce();
        let failed = usize::from(fault != 0);
        assert_eq!(
            polls(&reader.queue(RESUME_QUEUE)),
            (failed, 0),
            "fault {fault}"
        );
        assert_peer_closed(&lane_peer);
        primary.assert_closed();
        if fault == 0 {
            folder.as_ref().unwrap().assert_released();
        }
        drop(folder);
        released(&read_folder);
        assert!(!peer.linked(&Route::lane(0)), "no link is left");
        if fault == 8 {
            // The refused lane bound no channel, so its link did not go
            // with its folder.
            retire_link(peer, &Route::lane(1), trust, share);
        }
    }
    drop(resume_polls);
}
