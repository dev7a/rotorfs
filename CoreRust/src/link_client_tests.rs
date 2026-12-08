//! The making of a link, by itself: the hello it sends, the config it
//! takes, the key it keeps a link under, and the calls that end before a
//! queue pair is created. The link hello against a share server's own connection, and a
//! folder's attachment with requests end to end, are in
//! server/link_hello_tests.rs, which has both ends.
use super::*;
use crate::{
    channel::ChannelTable,
    helper::tests::{HostCalls, SOCKETS, Socket, pair},
    links::Timing,
    server_protocol::Hello,
};
use std::{
    cell::Cell,
    io::{Read, Write},
    os::unix::net::UnixStream,
    sync::atomic::Ordering::SeqCst,
    time::Duration,
};

const FINGERPRINT: &[u8; 64] = b"0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef";
const LOCAL: [u8; 16] = [0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2];
const REMOTE: [u8; 16] = [0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1];
const SHARE: [u8; 16] = [0x22; 16];
const TRUST: [u8; 16] = [0x11; 16];
const LINK: [u8; 16] = [0x4c; 16];

fn peer() -> Peer<'static> {
    Peer {
        fingerprint: FINGERPRINT,
        device: c"rdma_en7",
        local: LOCAL,
        remote: REMOTE,
        share: SHARE,
        trust: TRUST,
    }
}
/// A registry of a test's own, which is never freed: a link's thread would
/// borrow it for as long as the process runs.
fn registry() -> &'static Registry {
    Box::leak(Box::new(Registry::new(Timing {
        warm: 0.,
        slice: Duration::from_millis(1),
        stall: 1e9,
        clock: queue::monotonic,
    })))
}
/// The host's channels over socketpairs (helper_tests.rs), and a connect
/// that must not be called.
fn sockets() -> ChannelIo {
    let table: &ChannelTable = &SOCKETS;
    ChannelIo::complete(table).unwrap()
}
fn unasked(_: f64) -> Result<*mut c_void, c_int> {
    unreachable!("no channel is opened")
}
fn uncreated(_: &CStr, _: &[u8; 16]) -> endpoint::Setup {
    unreachable!("no queue pair is created")
}
/// A server's valid answer to `hello`: a link's config, which names `LINK`.
fn answer(hello: &[u8; HELLO]) -> [u8; CONFIG] {
    let mut config = [0; CONFIG];
    put_u32(&mut config, 0, protocol::TLShareConfigMagic as u32);
    put_u32(&mut config, 4, protocol::TLShareProtocolVersion as u32);
    put_u32(&mut config, 12, protocol::TLShareFlagReadWrite as u32);
    put_u32(&mut config, 16, protocol::TLShareCellBytes as u32);
    put_u32(&mut config, 20, protocol::TLShareCellReceiveDepth as u32);
    put_u32(&mut config, 24, protocol::TLShareMaximumRetries as u32);
    put_u32(&mut config, 28, protocol::TLShareAckEveryBatches as u32);
    put_u32(&mut config, 32, 5);
    config[36..52].copy_from_slice(&LINK);
    config[52..57].copy_from_slice(b"share");
    put_u32(&mut config, 116, protocol::TLShareTransportRDMA);
    config[124..156].copy_from_slice(&hello[16..48]);
    config
}

/// The link hello is one a share server takes as a link hello: a query
/// that requires RDMA, with Link, the share and the trust, the client's
/// GID and the server's, and no link ID, lane, session ID or secret.
#[test]
fn the_link_hello_is_one_a_server_takes() {
    let wire = hello(&peer());
    let flags = protocol::TLShareFlagAccessQuery
        | protocol::TLShareFlagRequireRDMA
        | protocol::TLShareFlagLink;
    assert_eq!(u32_at(&wire, 8), flags as u32);
    assert_eq!(flags, 0x218);
    let hello = Hello(wire);
    assert!(hello.valid(&SHARE));
    assert!(hello.linking() && !hello.attach());
    assert_eq!(hello.trust(), TRUST);
    assert_eq!((hello.client_gid(), hello.server_gid()), (LOCAL, REMOTE));
    assert_eq!(hello.link(), [0; 16]);
    assert!(hello.0[12..16] == [0; 4] && hello.0[48..96] == [0; 48]);
    assert!(!hello.valid(&[0x23; 16]));
}

/// A link's config is this build's, with no status, for the RDMA transport
/// and a link's cells, with a link ID and no channel, no session, a name,
/// and the share and trust of the hello. A status is the error; anything
/// else is EPROTO, a route probe's answer among them.
#[test]
fn a_links_config_names_its_id_and_nothing_else() {
    let hello = hello(&peer());
    let valid = answer(&hello);
    assert_eq!(answered(&valid, &hello), Ok(LINK));
    let mut read_only = valid;
    put_u32(&mut read_only, 12, 0);
    assert_eq!(answered(&read_only, &hello), Ok(LINK));
    let mut longest = valid;
    put_u32(&mut longest, 32, protocol::SHARE_NAME_BYTES as u32);
    assert_eq!(answered(&longest, &hello), Ok(LINK));

    type Change = fn(&mut [u8; CONFIG]);
    let invalid: [Change; 17] = [
        |c| c[3] ^= 1,
        |c| c[7] ^= 1,
        |c| put_u32(c, 12, protocol::TLShareFlagMetadataOnly as u32),
        // A route proof's frames, which a query that makes no link names.
        |c| put_u32(c, 16, protocol::TLShareSlotBytes as u32),
        |c| put_u32(c, 20, protocol::TLShareDepth as u32),
        |c| c[27] ^= 1,
        |c| c[31] ^= 1,
        |c| put_u32(c, 32, 0),
        |c| put_u32(c, 32, protocol::SHARE_NAME_BYTES as u32 + 1),
        |c| c[36..52].fill(0),
        |c| put_u32(c, 116, 0),
        |c| put_u32(c, 116, protocol::TLShareTransportTCP),
        |c| put_u32(c, 120, 1),
        |c| c[124] ^= 1,
        |c| c[155] ^= 1,
        |c| c[156] = 1,
        |c| c[203] = 1,
    ];
    for (index, change) in invalid.into_iter().enumerate() {
        let mut config = valid;
        change(&mut config);
        assert_eq!(answered(&config, &hello), Err(libc::EPROTO), "{index}");
    }
    // A status that is no errno.
    let mut config = valid;
    put_u32(&mut config, 8, 0x8000_0001);
    assert_eq!(answered(&config, &hello), Err(libc::EPROTO));
    assert_eq!(
        (refusal(0), refusal(u32::MAX), refusal(libc::ESTALE as u32)),
        (libc::EPROTO, libc::EPROTO, libc::ESTALE)
    );
    // A refusal's status, whatever else the config holds.
    let mut refused = [0; CONFIG];
    refused[..36].copy_from_slice(&valid[..36]);
    for status in [libc::EACCES, libc::ENODEV] {
        put_u32(&mut refused, 8, status as u32);
        assert_eq!(answered(&refused, &hello), Err(status));
        let mut config = valid;
        put_u32(&mut config, 8, status as u32);
        assert_eq!(answered(&config, &hello), Err(status));
    }
}

/// A link's key is the peer's fingerprint in lower case, as a server keeps
/// the fingerprint of its own peer, with this Mac's GID and the peer's: the
/// key a share's server builds from that peer's hello, in which this Mac's
/// GID is the server's (server/connection.rs, `key`). A
/// fingerprint that is not 64 hexadecimal digits and a GID that is none
/// have no key, and no call is made for them, nor for a peer with no share
/// or no trust: the host is not asked for a channel.
#[test]
fn a_peer_that_names_no_link_is_refused_before_any_channel() {
    let named = key(FINGERPRINT, &LOCAL, &REMOTE).unwrap();
    assert_eq!(
        &named.fingerprint,
        b"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    );
    assert_eq!((named.local, named.remote), (LOCAL, REMOTE));
    assert_eq!(peer().key(), Some(named));
    let mut digits = *FINGERPRINT;
    digits[40] = b'g';
    let broadcast = [0xff; 16];
    let refused = [
        Peer {
            fingerprint: &digits,
            ..peer()
        },
        Peer {
            local: [0; 16],
            ..peer()
        },
        Peer {
            remote: broadcast,
            ..peer()
        },
        Peer {
            share: [0; 16],
            ..peer()
        },
        Peer {
            trust: [0; 16],
            ..peer()
        },
    ];
    assert!(refused[..3].iter().all(|peer| peer.key().is_none()));
    let registry = registry();
    let stop = AtomicI32::new(0);
    let host = Host {
        io: sockets(),
        stop: &stop,
        deadline: f64::INFINITY,
        connect: &unasked,
    };
    for peer in &refused {
        let made = ensure(registry, peer, &host, uncreated);
        assert_eq!(made.err(), Some(libc::EINVAL));
    }
    assert!(registry.up(&named).is_none() && registry.empty());
}

/// A port the user turned off for folders dials no link: the call ends with
/// ENODEV before the host is asked for a channel, a hello is sent or a
/// queue pair is created, and the same call makes its attempt once the
/// port is on again.
#[test]
fn a_port_that_is_off_dials_no_link() {
    let _ports = crate::inventory::TEST_PORTS.lock();
    let registry = registry();
    let stop = AtomicI32::new(0);
    let off = Peer {
        device: c"rdma_en93",
        ..peer()
    };
    let host = Host {
        io: sockets(),
        stop: &stop,
        deadline: f64::INFINITY,
        connect: &unasked,
    };
    let names = [c"rdma_en93".as_ptr()];
    // SAFETY: one terminated name.
    let set = unsafe { crate::inventory::RotorFSSetFolderPortsOff(names.as_ptr(), 1) };
    assert_eq!(set, 0);
    assert_eq!(
        ensure(registry, &off, &host, uncreated).err(),
        Some(libc::ENODEV)
    );
    assert!(registry.up(&off.key().unwrap()).is_none());
    // SAFETY: no names.
    let set = unsafe { crate::inventory::RotorFSSetFolderPortsOff(ptr::null(), 0) };
    assert_eq!(set, 0);
    // On again, the call gets as far as asking the host.
    let asked = Cell::new(0);
    let refuses = |_: f64| {
        asked.set(asked.get() + 1);
        Err(libc::EHOSTUNREACH)
    };
    let host = Host {
        connect: &refuses,
        ..host
    };
    assert_eq!(
        ensure(registry, &off, &host, uncreated).err(),
        Some(libc::EHOSTUNREACH)
    );
    assert_eq!(asked.get(), 1);
}

/// A host that opens no channel fails the call with its error, and a
/// channel it opens is cancelled and released when the call ends. The
/// queue pair is created only once the server answered the link hello: a
/// config that refuses the hello creates none, and one that answers it
/// creates one, here on a device that has none for the link. A config that
/// says EALREADY creates none either: the peer's own link hello is in
/// flight, and the call waits for the link the peer brings, which here
/// does not come. No link is up after any of them, and the next call asks
/// the host again.
#[test]
fn a_call_that_makes_no_link_leaves_nothing() {
    let registry = registry();
    let stop = AtomicI32::new(0);
    let asked = Cell::new(0);
    let refuses = |_: f64| {
        asked.set(asked.get() + 1);
        Err(libc::EHOSTUNREACH)
    };
    let host = Host {
        io: sockets(),
        stop: &stop,
        deadline: f64::INFINITY,
        connect: &refuses,
    };
    for round in 1..=2 {
        let made = ensure(registry, &peer(), &host, uncreated);
        assert_eq!(made.err(), Some(libc::EHOSTUNREACH));
        assert_eq!(asked.get(), round);
    }
    let null = |_: f64| Ok(ptr::null_mut());
    let host = Host {
        connect: &null,
        ..host
    };
    let made = ensure(registry, &peer(), &host, uncreated);
    assert_eq!(made.err(), Some(libc::EIO));

    // A channel to the pinned peer, whose server has answered `config`
    // when the hello is sent: what the call returns, and how often it
    // created a queue pair. The server's end then reads the hello, and
    // nothing else.
    let mut lowered = *FINGERPRINT;
    lowered.make_ascii_lowercase();
    let run = |registry: &'static Registry, config: &[u8; CONFIG]| {
        let calls = Arc::new(HostCalls::default());
        let (ours, theirs) = pair();
        let mut theirs = UnixStream::from(theirs);
        theirs.write_all(config).unwrap();
        let opens = |_: f64| {
            let mut socket = Socket::new(ours.try_clone().unwrap(), &lowered, b"");
            socket.calls = Arc::clone(&calls);
            Ok(socket.into_channel())
        };
        let host = Host {
            io: sockets(),
            stop: &stop,
            deadline: f64::INFINITY,
            connect: &opens,
        };
        let created = Cell::new(0);
        let made = ensure(registry, &peer(), &host, |device, gid| {
            assert_eq!((device, gid), (c"rdma_en7", &LOCAL));
            created.set(created.get() + 1);
            endpoint::Setup {
                error: libc::ENODEV,
                stage: 3,
                ..endpoint::Setup::default()
            }
        });
        assert_eq!(
            (calls.cancels.load(SeqCst), calls.releases.load(SeqCst)),
            (1, 1)
        );
        // The client's end is closed.
        drop(ours);
        let mut sent = Vec::new();
        theirs.read_to_end(&mut sent).unwrap();
        assert_eq!(sent, hello(&peer()));
        assert!(registry.up(&peer().key().unwrap()).is_none());
        (made.err(), created.get())
    };
    let answered = answer(&hello(&peer()));
    assert_eq!(run(registry, &answered), (Some(libc::ENODEV), 1));
    let status = |status: c_int| {
        let mut config = answered;
        put_u32(&mut config, 8, status as u32);
        config
    };
    assert_eq!(
        run(registry, &status(libc::EACCES)),
        (Some(libc::EACCES), 0)
    );
    assert_eq!(
        run(registry, &status(libc::ENODEV)),
        (Some(libc::ENODEV), 0)
    );
    // ENOMEM is this Mac's port with no queue pair to give, and nothing
    // else: a peer that answers it, and a host whose connect reports it,
    // asked the port for none, and the call fails with ENOBUFS.
    assert_eq!(
        run(registry, &status(libc::ENOMEM)),
        (Some(libc::ENOBUFS), 0)
    );
    let starved = |_: f64| Err(libc::ENOMEM);
    let host = Host {
        connect: &starved,
        ..host
    };
    let made = ensure(registry, &peer(), &host, uncreated);
    assert_eq!(made.err(), Some(libc::ENOBUFS));
    // The registry of a call that gives way has no time to wait in.
    let hurried: &'static Registry = Box::leak(Box::new(Registry::new(Timing {
        warm: 0.,
        slice: Duration::from_millis(1),
        stall: 0.,
        clock: queue::monotonic,
    })));
    assert_eq!(
        run(hurried, &status(libc::EALREADY)),
        (Some(libc::ETIMEDOUT), 0)
    );
    assert!(registry.empty() && hurried.empty());
}

/// A creation that failed is the endpoint's error as its creation reports
/// it, with two exceptions. A queue pair the device refused with ENOMEM is ENOMEM:
/// the port's queue pairs are all taken, which the host tells from every
/// other failure. So that it can, the one other creation that reports
/// ENOMEM, a slab that could not be allocated, is ENOBUFS. Another step's
/// ENOMEM, and a queue pair refused with another error, stay the EIO a lane
/// reports for a verbs step.
#[test]
fn only_a_refused_queue_pair_is_enomem() {
    let failed = |error: c_int, step: (c_int, u32)| endpoint::Setup {
        error,
        stage: 5,
        created: resources::Created {
            error: step.0,
            stage: step.1,
            ..resources::Created::default()
        },
        ..endpoint::Setup::default()
    };
    let cases = [
        (
            libc::EIO,
            (libc::ENOMEM, endpoint::QUEUE_PAIR_STAGE),
            libc::ENOMEM,
        ),
        (
            libc::EIO,
            (libc::EBUSY, endpoint::QUEUE_PAIR_STAGE),
            libc::EIO,
        ),
        (libc::EIO, (libc::ENOMEM, 3), libc::EIO),
        (libc::EIO, (libc::ENOMEM, 6), libc::EIO),
        (libc::EIO, (libc::ENOMEM, 9), libc::EIO),
        (libc::ENOMEM, (libc::ENOMEM, 1), libc::ENOBUFS),
        (libc::ENFILE, (libc::ENFILE, 1), libc::ENFILE),
    ];
    for (error, step, expected) in cases {
        assert_eq!(
            endpoint::creation_error(&failed(error, step)),
            expected,
            "{step:?}"
        );
    }
    let unlisted = endpoint::Setup {
        error: libc::ENODEV,
        stage: 3,
        ..endpoint::Setup::default()
    };
    assert_eq!(endpoint::creation_error(&unlisted), libc::ENODEV);
}
