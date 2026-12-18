//! The route probe: its configuration at its header offsets, the server's
//! answers and route lists it accepts, its records byte for byte, its
//! channels pinned to the server's fingerprint, the route list asked for
//! over one channel, and one route proven as the share server's client over
//! two made-up devices joined as two Macs' ports, against the server's own
//! side of the exchange and the proof (server_route.rs); and whole runs over
//! those devices: the endpoints each opens, the routes it tries in turn, the
//! stop and the budget it checks between them, and the result it writes.
//! A test that waits reads a clock that stands still (helper::tests), on its
//! own thread and on each route server's, so no deadline passes while one
//! thread waits for another: a budget is spent only when the test moves the
//! clock, and a wait that outlives the clock's hang guard fails its test.
use super::*;
use crate::{
    endpoint::tests::{CREATION, with_devices},
    helper::tests::{
        EventFile, HostCalls, Mac, SOCKETS, Socket, advance, freeze, linked, moves, pair, stderr_of,
    },
    ibv, inventory,
};
use std::{
    collections::VecDeque,
    ffi::CString,
    io::{Read, Write},
    mem::offset_of,
    os::unix::net::UnixStream,
    ptr,
    sync::{Arc, Mutex, PoisonError, mpsc},
    thread::{self, JoinHandle},
};

const TRUST: [u8; 16] = [0x11; 16];
const SHARE: [u8; 16] = [0x22; 16];
/// The pinned fingerprint as the host hands it, in mixed case, and as the
/// server's TLS layer presents it.
const FINGERPRINT: &CStr = c"0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef";
const PRESENTED: &[u8; 64] = b"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const CLIENT_GID: [u8; 16] = [0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2];
const SERVER_GID: [u8; 16] = [0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1];
const OTHER_GID: [u8; 16] = [0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3];

/// The server's valid answer to `hello`, granting `granted`.
fn answer(hello: &[u8; HELLO], granted: u32) -> [u8; CONFIG] {
    let mut config = [0; CONFIG];
    put_u32(&mut config, 0, protocol::TLShareConfigMagic as u32);
    put_u32(&mut config, 4, protocol::TLShareProtocolVersion as u32);
    put_u32(&mut config, 12, granted);
    put_u32(&mut config, 16, protocol::TLShareSlotBytes as u32);
    put_u32(&mut config, 20, protocol::TLShareDepth as u32);
    put_u32(&mut config, 24, protocol::TLShareMaximumRetries as u32);
    put_u32(&mut config, 28, protocol::TLShareAckEveryBatches as u32);
    put_u32(&mut config, 32, 5);
    config[52..57].copy_from_slice(b"share");
    config[124..156].copy_from_slice(&hello[16..48]);
    config
}
/// A route list of `gids`, in the order given.
fn route_list(gids: &[[u8; 16]]) -> [u8; ROUTE_LIST] {
    let mut list = [0; ROUTE_LIST];
    put_u32(&mut list, 0, protocol::TLShareRDMARouteListMagic as u32);
    put_u32(&mut list, 4, protocol::TLShareProtocolVersion as u32);
    put_u32(&mut list, 8, gids.len() as u32);
    for (index, gid) in gids.iter().enumerate() {
        list[16 + 16 * index..32 + 16 * index].copy_from_slice(gid);
    }
    list
}

/// What one connect finds: a refusal with this errno, or a channel whose
/// TLS peer presents `presents`, served by `serve` on a thread of its own.
enum Connection {
    Refused(c_int),
    Open {
        presents: [u8; 64],
        serve: Box<dyn FnOnce(UnixStream) + Send>,
    },
    /// A channel whose fingerprint copy fails with this errno, though it
    /// wrote the pinned fingerprint.
    Uncopied(c_int),
}
/// The share server the probe's connects reach, one connection at a time,
/// and what each connect asked for: (address, port, fingerprint, timeout).
#[derive(Default)]
struct Server {
    connections: Mutex<VecDeque<Connection>>,
    calls: Mutex<Vec<(String, u16, String, c_int)>>,
    serving: Mutex<Vec<JoinHandle<()>>>,
    host: Arc<HostCalls>,
}
impl Server {
    fn new(connections: impl IntoIterator<Item = Connection>) -> Self {
        Self {
            connections: Mutex::new(connections.into_iter().collect()),
            ..Self::default()
        }
    }
    fn calls(&self) -> Vec<(String, u16, String, c_int)> {
        self.calls
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }
    /// Waits for every connection's server to finish.
    fn join(&self) {
        let serving = std::mem::take(&mut *self.serving.lock().unwrap());
        for thread in serving {
            thread.join().unwrap();
        }
    }
}
unsafe extern "C" fn connect(
    context: *mut c_void,
    address: *const c_char,
    port: u16,
    fingerprint: *const c_char,
    timeout: c_int,
    error: *mut c_int,
) -> *mut c_void {
    // SAFETY: the test's server, and the probe's strings and output.
    let (server, address, fingerprint) = unsafe {
        (
            &*context.cast::<Server>(),
            CStr::from_ptr(address).to_str().unwrap().to_owned(),
            CStr::from_ptr(fingerprint).to_str().unwrap().to_owned(),
        )
    };
    server
        .calls
        .lock()
        .unwrap()
        .push((address, port, fingerprint, timeout));
    let next = server.connections.lock().unwrap().pop_front();
    match next {
        None | Some(Connection::Refused(_)) => {
            let code = match next {
                Some(Connection::Refused(code)) => code,
                _ => libc::ECONNREFUSED,
            };
            // SAFETY: the probe's error output.
            unsafe { *error = code };
            ptr::null_mut()
        }
        Some(Connection::Open { presents, serve }) => {
            let (ours, theirs) = pair();
            let theirs = UnixStream::from(theirs);
            server
                .serving
                .lock()
                .unwrap()
                .push(thread::spawn(move || serve(theirs)));
            let mut socket = Socket::new(ours, &presents, b"");
            socket.calls = Arc::clone(&server.host);
            socket.into_channel()
        }
        Some(Connection::Uncopied(code)) => {
            let mut socket = Socket::new(pair().0, PRESENTED, b"");
            socket.copy_errors.0 = code;
            socket.calls = Arc::clone(&server.host);
            socket.into_channel()
        }
    }
}
fn config(server: &Server, events: c_int, stop: &AtomicI32) -> Config {
    Config {
        address: c"169.254.20.1".as_ptr(),
        port: 19_820,
        device: c"rdma_en7".as_ptr(),
        peer_fingerprint: FINGERPRINT.as_ptr(),
        trust: TRUST,
        share: SHARE,
        events,
        channel_io: &SOCKETS,
        context: ptr::from_ref(server).cast_mut().cast(),
        connect: Some(connect),
        stop,
    }
}
/// A server that reads the hello, sends it to `hellos`, and answers with
/// `config` and then `rest`.
fn answering(
    hellos: &std::sync::mpsc::Sender<[u8; HELLO]>,
    reply: impl FnOnce(&[u8; HELLO]) -> Vec<u8> + Send + 'static,
) -> Connection {
    let hellos = hellos.clone();
    Connection::Open {
        presents: *PRESENTED,
        serve: Box::new(move |mut stream| {
            let mut hello = [0; HELLO];
            if stream.read_exact(&mut hello).is_err() {
                return;
            }
            hellos.send(hello).unwrap();
            let _ = stream.write_all(&reply(&hello));
            // Holds the channel open until the probe closes it.
            let _ = stream.read(&mut [0; 1]);
        }),
    }
}

/// A server that reads the hello, sends it to `hellos`, and closes. It
/// shuts its socket down first, which a child that is mid-spawn and holds a
/// copy of the descriptor cannot hold back, as it could a close alone.
fn closing(hellos: &std::sync::mpsc::Sender<[u8; HELLO]>) -> Connection {
    let hellos = hellos.clone();
    Connection::Open {
        presents: *PRESENTED,
        serve: Box::new(move |mut stream| {
            let mut hello = [0; HELLO];
            stream.read_exact(&mut hello).unwrap();
            hellos.send(hello).unwrap();
            stream.shutdown(std::net::Shutdown::Both).unwrap();
        }),
    }
}

#[test]
fn configuration_keeps_its_header_offsets() {
    for (field, offset) in [
        (offset_of!(Config, address), 0),
        (offset_of!(Config, port), 8),
        (offset_of!(Config, device), 16),
        (offset_of!(Config, peer_fingerprint), 24),
        (offset_of!(Config, trust), 32),
        (offset_of!(Config, share), 48),
        (offset_of!(Config, events), 64),
        (offset_of!(Config, channel_io), 72),
        (offset_of!(Config, context), 80),
        (offset_of!(Config, connect), 88),
        (offset_of!(Config, stop), 96),
    ] {
        assert_eq!(field, offset as usize);
    }
}

/// A route list is valid GIDs in strictly ascending order, at most eight,
/// and zero past the count, under this build's header; the list the share
/// server copies from its devices is one.
#[test]
fn route_lists_are_validated() {
    let valid = route_list(&[SERVER_GID, CLIENT_GID, OTHER_GID]);
    assert!(route_list_valid(&valid));
    assert!(route_list_valid(&route_list(&[])));
    let eight: Vec<[u8; 16]> = (1..=8)
        .map(|last| {
            let mut gid = SERVER_GID;
            gid[15] = last;
            gid
        })
        .collect();
    assert!(route_list_valid(&route_list(&eight)));
    let invalid: [fn(&mut [u8; ROUTE_LIST]); 9] = [
        |l| l[3] ^= 1,
        |l| l[7] ^= 1,
        |l| l[15] = 1,
        |l| put_u32(l, 8, 9),
        |l| l[16 + 48] = 1,
        |l| l[32..48].copy_from_slice(&SERVER_GID),
        |l| l[32..48].fill(0),
        |l| l[32] = 0xff,
        |l| l.copy_within(16..32, 48),
    ];
    for change in invalid {
        let mut list = valid;
        change(&mut list);
        assert!(!route_list_valid(&list));
    }
    let mut list = [0x5a; ROUTE_LIST];
    // SAFETY: a terminated name and one writable route-list record; the
    // made-up devices carry 0x11… and 0x22…, and a query over a bridge
    // could have come through either.
    let copied = with_devices(0, || unsafe {
        inventory::RotorFSCopyRDMARouteList(c"bridge0".as_ptr(), list.as_mut_ptr())
    });
    assert_eq!(copied, 0);
    assert!(route_list_valid(&list));
    assert_eq!(u32_at(&list, 8), 2);
    assert_eq!(
        (&list[16..32], &list[32..48]),
        (&[0x11; 16][..], &[0x22; 16][..])
    );
}

/// The server's answer must be this build's, with its fixed geometry, no
/// status, transport, reserved word or session, nothing granted beyond
/// read-write, a name, and the hello's share and trust.
#[test]
fn answers_are_validated() {
    let stop = AtomicI32::new(0);
    let server = Server::default();
    let config = config(&server, 0, &stop);
    let hello = hello(&config, protocol::TLShareFlagAccessQuery as u64);
    assert_eq!(&hello[16..32], &SHARE);
    assert_eq!(&hello[32..48], &TRUST);
    assert_eq!(
        u32_at(&hello, 8) as u64,
        protocol::TLShareFlagAccessQuery as u64
    );
    assert!(hello[96..].iter().all(|&b| b == 0));
    assert!(config_valid(&answer(&hello, 0), &hello));
    assert!(config_valid(
        &answer(&hello, protocol::TLShareFlagReadWrite as u32),
        &hello
    ));
    let mut longest = answer(&hello, 0);
    put_u32(&mut longest, 32, 64);
    assert!(config_valid(&longest, &hello));
    let invalid: [fn(&mut [u8; CONFIG]); 17] = [
        |a| a[0] ^= 1,
        |a| a[7] ^= 1,
        |a| put_u32(a, 8, libc::EPERM as u32),
        |a| {
            put_u32(
                a,
                12,
                (protocol::TLShareFlagReadWrite | protocol::TLShareFlagBulkTCP) as u32,
            )
        },
        |a| a[19] ^= 1,
        |a| a[23] ^= 1,
        |a| a[27] ^= 1,
        |a| a[31] ^= 1,
        |a| put_u32(a, 32, 0),
        |a| put_u32(a, 32, 65),
        |a| put_u32(a, 116, 1),
        |a| put_u32(a, 120, 1),
        |a| a[124] ^= 1,
        |a| a[155] ^= 1,
        |a| a[156] = 1,
        |a| a[203] = 1,
        |a| a[171] = 1,
    ];
    for change in invalid {
        let mut answer = answer(&hello, 0);
        change(&mut answer);
        assert!(!config_valid(&answer, &hello));
    }
}

/// The result, byte for byte: the access granted, the route in lowercase
/// hexadecimal, the device and the pinned identities, the fingerprint in
/// lowercase.
#[test]
fn the_result_is_byte_for_byte() {
    let line = |granted| {
        result_line(
            granted,
            &CLIENT_GID,
            &SERVER_GID,
            "rdma_en7",
            FINGERPRINT.to_bytes(),
            &TRUST,
            &SHARE,
        )
    };
    let expected = |access: &str| {
        format!(
            "{{\"access\":\"{access}\",\"clientGID\":\"fe800000000000000000000000000002\",\
             \"serverGID\":\"fe800000000000000000000000000001\",\"device\":\"rdma_en7\",\
             \"peerFingerprint\":\"{}\",\
             \"trustID\":\"11111111-1111-1111-1111-111111111111\",\
             \"shareID\":\"22222222-2222-2222-2222-222222222222\"}}\n",
            std::str::from_utf8(PRESENTED).unwrap()
        )
    };
    assert_eq!(
        line(protocol::TLShareFlagReadWrite as u32),
        expected("read_write")
    );
    assert_eq!(line(0), expected("read_only"));
}

/// A configuration the option parser would refuse is refused here too.
#[test]
fn incomplete_configurations_are_refused() {
    let stop = AtomicI32::new(0);
    let server = Server::default();
    let complete = config(&server, 0, &stop);
    // SAFETY: a complete configuration with static strings.
    assert!(unsafe { Probe::new(&complete) }.is_some());
    let long = CString::new(vec![b'a'; 64]).unwrap();
    let longest = CString::new(vec![b'a'; 63]).unwrap();
    let changes: [&dyn Fn(&mut Config); 14] = [
        &|c| c.address = ptr::null(),
        &|c| c.device = ptr::null(),
        &|c| c.peer_fingerprint = ptr::null(),
        &|c| c.port = 0,
        &|c| c.events = -1,
        &|c| c.trust = [0; 16],
        &|c| c.share = [0; 16],
        &|c| c.channel_io = ptr::null(),
        &|c| c.connect = None,
        &|c| c.device = c"".as_ptr(),
        &|c| c.device = c"rdma-en7".as_ptr(),
        &|c| c.device = long.as_ptr(),
        &|c| c.peer_fingerprint = c"0123".as_ptr(),
        &|c| {
            c.peer_fingerprint =
                c"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdeg".as_ptr()
        },
    ];
    for change in changes {
        let mut changed = config(&server, 0, &stop);
        change(&mut changed);
        // SAFETY: the configuration's strings are static or live.
        assert!(unsafe { Probe::new(&changed) }.is_none());
    }
    let mut changed = config(&server, 0, &stop);
    changed.device = longest.as_ptr();
    // SAFETY: as above.
    assert!(unsafe { Probe::new(&changed) }.is_some());
    assert!(device_valid(b"rdma_en7") && device_valid(b"A_9"));
    assert!(!device_valid(b"rdma en7") && !device_valid(b"") && !device_valid(&[b'a'; 64]));
}

/// A channel is pinned to the configured fingerprint, which the TLS peer
/// must present, whatever its case; a channel whose peer presents another is
/// cancelled and released. A refused connect reports its errno, EIO for
/// none, and a connect past the deadline is not attempted. On a clock that
/// stands still, each connect is given all of the time left.
#[test]
fn channels_are_pinned_to_the_servers_fingerprint() {
    let _clock = freeze();
    let stop = AtomicI32::new(0);
    let quiet = || Connection::Open {
        presents: *PRESENTED,
        serve: Box::new(drop),
    };
    let server = Server::new([
        quiet(),
        Connection::Open {
            presents: [b'f'; 64],
            serve: Box::new(drop),
        },
        Connection::Uncopied(libc::EIO),
        Connection::Refused(libc::EHOSTUNREACH),
        Connection::Refused(0),
    ]);
    let config = config(&server, 0, &stop);
    // SAFETY: a complete configuration with static strings.
    let probe = unsafe { Probe::new(&config) }.unwrap();
    let deadline = queue::monotonic() + 2.;
    let link = probe.connect(deadline).unwrap();
    drop(link);
    assert_eq!(probe.connect(deadline).err(), Some(libc::EACCES));
    assert_eq!(probe.connect(deadline).err(), Some(libc::EACCES));
    assert_eq!(probe.connect(deadline).err(), Some(libc::EHOSTUNREACH));
    assert_eq!(probe.connect(deadline).err(), Some(libc::EIO));
    assert_eq!(
        probe.connect(queue::monotonic() - 1.).err(),
        Some(libc::ETIMEDOUT)
    );
    server.join();
    let calls = server.calls();
    assert_eq!(calls.len(), 5);
    for (address, port, fingerprint, timeout) in calls {
        assert_eq!((address.as_str(), port), ("169.254.20.1", 19_820));
        assert_eq!(fingerprint.as_bytes(), FINGERPRINT.to_bytes());
        assert_eq!(timeout, 2000);
    }
    assert_eq!(server.host.cancels.load(SeqCst), 3);
    assert_eq!(server.host.releases.load(SeqCst), 3);
}

/// The route list comes over one channel: an access query that asks for it,
/// with no route named, then the list. A refused connection, a server that
/// closes, a status in its answer and a list that is not valid each fail
/// the probe with their own errno, except ENOMEM: a probe's ENOMEM is this
/// Mac's port with no queue pair to give, and neither a connection nor a
/// server's status is that, so each is ENOBUFS.
#[test]
fn the_route_list_is_asked_for_over_one_channel() {
    let _clock = freeze();
    let stop = AtomicI32::new(0);
    let (hellos, heard) = std::sync::mpsc::channel();
    let granted = protocol::TLShareFlagReadWrite as u32;
    let list = route_list(&[SERVER_GID, OTHER_GID]);
    let reply = move |hello: &[u8; HELLO]| {
        let mut bytes = answer(hello, granted).to_vec();
        bytes.extend_from_slice(&list);
        bytes
    };
    let status = |hello: &[u8; HELLO]| {
        let mut answer = answer(hello, 0);
        put_u32(&mut answer, 8, libc::EPERM as u32);
        answer.to_vec()
    };
    let invalid = |hello: &[u8; HELLO]| {
        let mut bytes = answer(hello, 0).to_vec();
        bytes.extend_from_slice(&route_list(&[OTHER_GID, SERVER_GID]));
        bytes
    };
    let starved = |hello: &[u8; HELLO]| {
        let mut answer = answer(hello, 0);
        put_u32(&mut answer, 8, libc::ENOMEM as u32);
        answer.to_vec()
    };
    let server = Server::new([
        answering(&hellos, reply),
        Connection::Refused(libc::ECONNREFUSED),
        closing(&hellos),
        answering(&hellos, status),
        answering(&hellos, invalid),
        Connection::Refused(libc::ENOMEM),
        answering(&hellos, starved),
    ]);
    let config = config(&server, 0, &stop);
    // SAFETY: a complete configuration with static strings.
    let probe = unsafe { Probe::new(&config) }.unwrap();
    let total = queue::monotonic() + PROBE_SECONDS;
    assert_eq!(probe.routes(total), Ok((granted, list)));
    let hello = heard.recv().unwrap();
    assert_eq!(
        u32_at(&hello, 8) as u64,
        protocol::TLShareFlagAccessQuery as u64 | protocol::TLShareFlagRouteList as u64
    );
    assert!(hello[96..128].iter().all(|&b| b == 0));
    let failed = |error, text: &str| Err(Failed::new(error, text));
    assert_eq!(
        probe.routes(total),
        failed(
            libc::ECONNREFUSED,
            "the authenticated route list connection failed"
        )
    );
    let no_list = "the server returned no valid RDMA route list";
    assert_eq!(probe.routes(total), failed(libc::ECONNRESET, no_list));
    assert_eq!(probe.routes(total), failed(libc::EPERM, no_list));
    assert_eq!(probe.routes(total), failed(libc::EPROTO, no_list));
    assert_eq!(
        probe.routes(total),
        failed(
            libc::ENOBUFS,
            "the authenticated route list connection failed"
        )
    );
    assert_eq!(probe.routes(total), failed(libc::ENOBUFS, no_list));
    server.join();
}

/// A list of `gids` the server sends after its answer granting `granted`.
fn listing(granted: u32, gids: &[[u8; 16]]) -> impl FnOnce(&[u8; HELLO]) -> Vec<u8> + Send {
    sending(granted, route_list(gids))
}
/// `list`, which the server sends after its answer granting `granted`.
fn sending(granted: u32, list: [u8; ROUTE_LIST]) -> impl FnOnce(&[u8; HELLO]) -> Vec<u8> + Send {
    move |hello| {
        let mut bytes = answer(hello, granted).to_vec();
        bytes.extend_from_slice(&list);
        bytes
    }
}
/// The route list a share server answers a query that arrived over
/// `arrival` with, by the inventory's own rule, from its active ports as
/// (device, GID).
fn listed(arrival: Option<&str>, ports: &[(&str, [u8; 16])]) -> [u8; ROUTE_LIST] {
    let mut list = route_list(&[]);
    for (device, gid) in ports {
        if inventory::carries(arrival.map(str::as_bytes), device.as_bytes()) {
            inventory::insert(&mut list, gid).unwrap();
        }
    }
    list
}

/// A query is carried by the server's port on its own cable: the device a
/// Thunderbolt interface names (enN, rdma_enN) and no other, every port for
/// a bridge, which does not say which member carried it, and no port for an
/// interface the host could not name.
#[test]
fn a_query_is_carried_by_the_port_on_its_cable() {
    let over = |arrival: &str, device: &str| {
        inventory::carries(Some(arrival.as_bytes()), device.as_bytes())
    };
    assert!(over("en7", "rdma_en7") && over("en10", "rdma_en10"));
    for (arrival, device) in [
        ("en7", "rdma_en6"),
        ("en7", "rdma_en70"),
        ("en70", "rdma_en7"),
        ("en7", "en7"),
        ("en7", "mlx5_0"),
        ("", "rdma_"),
        ("bridge", "rdma_en7"),
        ("bridgeX", "rdma_en7"),
    ] {
        assert!(!over(arrival, device), "{arrival} {device}");
    }
    for device in ["rdma_en6", "rdma_en7", "mlx5_0", "rdma_bridge0", ""] {
        assert!(
            over("bridge0", device) && over("bridge12", device),
            "{device}"
        );
    }
    assert!(!inventory::carries(None, b"rdma_en7"));
}

/// Two Macs on two cables, client rdma_en1 to server rdma_en6 and client
/// rdma_en6 to server rdma_en7, with the server's two GIDs in either order,
/// so that each client device's partner sorts first once and last once. A
/// probe from each device asks for the route list over its own cable, and
/// the server lists only its port on that cable; the probe reopens its
/// device once and makes one attempt, toward that GID, and the server makes
/// one queue pair for it, which moves toward the probe's own. No probe asks
/// for or tries the other cable's GID.
#[test]
fn each_probe_tries_only_the_server_port_on_its_own_cable() {
    const LOW: [u8; 16] = [0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0xc4, 0x3b, 0, 0, 0, 0, 0, 1];
    const HIGH: [u8; 16] = [0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0xc5, 0x3b, 0, 0, 0, 0, 0, 1];
    const CLIENT_EN1: [u8; 16] = [0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0xd0, 0xd7, 0, 0, 0, 0, 0, 1];
    const CLIENT_EN6: [u8; 16] = [0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0xd1, 0xd7, 0, 0, 0, 0, 0, 1];
    let _clock = freeze();
    let granted = protocol::TLShareFlagReadWrite as u32;
    for (server_en6, server_en7) in [(LOW, HIGH), (HIGH, LOW)] {
        let ports = [("rdma_en6", server_en6), ("rdma_en7", server_en7)];
        // Each client device, the scoped server address its route uses,
        // the server interface that address arrives over, and the GIDs of
        // the two ports on that cable.
        for (device, address, arrival, client_gid, server_gid) in [
            (c"rdma_en1", c"fe80::c4%en1", "en6", CLIENT_EN1, server_en6),
            (c"rdma_en6", c"fe80::c5%en6", "en7", CLIENT_EN6, server_en7),
        ] {
            let list = listed(Some(arrival), &ports);
            assert!(route_list_valid(&list));
            assert_eq!(u32_at(&list, 8), 1);
            assert_eq!(&list[16..32], &server_gid);

            let stop = AtomicI32::new(0);
            let events = EventFile::new();
            let (_wire, [mut client, mut server_mac]) =
                linked(2 * FRAME as usize, [client_gid, server_gid]);
            let (client_qp, server_qp) = (client.qp(), server_mac.qp());
            let (hellos, heard) = mpsc::channel();
            let first = hellos.clone();
            let server = Server::new([
                answering(&hellos, sending(granted, list)),
                Connection::Open {
                    presents: *PRESENTED,
                    serve: Box::new(move |stream| {
                        assert_eq!(
                            serve_route(stream, &mut server_mac, granted, &first),
                            Ok(())
                        );
                    }),
                },
            ]);
            let config = Config {
                address: address.as_ptr(),
                device: device.as_ptr(),
                ..config(&server, events.fd(), &stop)
            };
            // SAFETY: a complete configuration with static strings.
            let probe = unsafe { Probe::new(&config) }.unwrap();
            let mut opened = Vec::new();
            let result = probe.run(
                queue::monotonic() + PROBE_SECONDS,
                opener(&mut client, &mut opened, |_| Ok(())),
            );
            server.join();
            assert_eq!(result, Ok(()), "{device:?}");
            let name = device.to_str().unwrap().to_owned();
            assert_eq!(
                opened,
                [
                    (name.clone(), None, 4096, 2),
                    (name.clone(), Some(client_gid), 4096, 2)
                ]
            );
            let calls = server.calls();
            assert_eq!(calls.len(), 2);
            assert!(calls.iter().all(|call| call.0 == address.to_str().unwrap()));
            let listed_hello = heard.recv().unwrap();
            assert_eq!(
                u32_at(&listed_hello, 8) as u64,
                (protocol::TLShareFlagAccessQuery | protocol::TLShareFlagRouteList) as u64
            );
            let tried = heard.recv().unwrap();
            assert_eq!(
                (&tried[96..112], &tried[112..128]),
                (&client_gid[..], &server_gid[..])
            );
            assert!(heard.try_recv().is_err());
            assert_eq!(
                moves(server_qp),
                [(ibv::IBV_QPS_RTR, client_qp), (ibv::IBV_QPS_RTS, 0)]
            );
            assert_eq!(
                moves(client_qp),
                [(ibv::IBV_QPS_RTR, server_qp), (ibv::IBV_QPS_RTS, 0)]
            );
            assert_eq!(
                events.text(),
                result_line(
                    granted,
                    &client_gid,
                    &server_gid,
                    &name,
                    FINGERPRINT.to_bytes(),
                    &TRUST,
                    &SHARE,
                )
            );
        }
    }
}

/// A query over an interface with no server port on its cable, or one the
/// host could not name, is answered with no route: the probe fails with
/// ENODEV after its one list connection, without reopening its device or
/// trying any GID, and writes nothing.
#[test]
fn a_cable_with_no_server_port_fails_the_probe_at_once() {
    let _clock = freeze();
    let ports = [("rdma_en6", SERVER_GID), ("rdma_en7", OTHER_GID)];
    for arrival in [Some("en9"), Some("en2"), None] {
        let list = listed(arrival, &ports);
        assert_eq!(list, route_list(&[]));
        let stop = AtomicI32::new(0);
        let events = EventFile::new();
        let (_wire, [mut client, _]) = linked(2 * FRAME as usize, [CLIENT_GID, SERVER_GID]);
        let (hellos, _heard) = mpsc::channel();
        let server = Server::new([answering(&hellos, sending(0, list))]);
        let config = config(&server, events.fd(), &stop);
        // SAFETY: a complete configuration with static strings.
        let probe = unsafe { Probe::new(&config) }.unwrap();
        let mut opened = Vec::new();
        let result = probe.run(
            queue::monotonic() + PROBE_SECONDS,
            opener(&mut client, &mut opened, |_| Ok(())),
        );
        server.join();
        assert_eq!(
            result,
            Err(Failed::new(
                libc::ENODEV,
                "no advertised RDMA route was proven"
            ))
        );
        assert_eq!(opened, [initial()]);
        assert_eq!(server.calls().len(), 1);
        assert_eq!(events.text(), "");
    }
}
/// What a run asked to open: (device, GID, message bytes, depth).
type Opened = (String, Option<[u8; 16]>, u32, u32);
/// The opener a run takes in place of Endpoint::open: it records each ask in
/// `opened`, lets `then` answer it by its count from 1, and opens `mac`'s
/// endpoint over as much of its slab as the ask's geometry takes.
fn opener<'a>(
    mac: &'a mut Mac,
    opened: &'a mut Vec<Opened>,
    mut then: impl FnMut(usize) -> Result<(), c_int> + 'a,
) -> impl FnMut(&CStr, Option<&[u8; 16]>, u32, u32) -> Result<Endpoint, c_int> + 'a {
    move |device, gid, message, depth| {
        opened.push((
            device.to_str().unwrap().to_owned(),
            gid.copied(),
            message,
            depth,
        ));
        then(opened.len())?;
        let bytes = message as usize * depth as usize;
        assert!(bytes <= mac.slab.len());
        let mut endpoint = mac.endpoint();
        endpoint.view.slab_bytes = bytes;
        endpoint.view.data_bytes = bytes;
        Ok(endpoint)
    }
}
/// What a run asks to open first: the device it is named, on any route.
fn initial() -> Opened {
    ("rdma_en7".to_owned(), None, 4096, 2)
}
/// What a run asks to open for each server GID: the same device, on the
/// route the first endpoint reported.
fn reopen() -> Opened {
    ("rdma_en7".to_owned(), Some(CLIENT_GID), 4096, 2)
}

/// A run opens the device it is named to learn its route, asks for the route
/// list, then for each server GID in turn, as a list over a bridge holds
/// several, reopens that device on that route, two 4096-byte frames each
/// time, and tries the GID; one it cannot prove gives way to the next. The
/// first route proven is written, and the run ends there.
#[test]
fn a_run_reopens_the_exact_route_for_each_server_gid_and_writes_the_first_proven() {
    let _clock = freeze();
    let stop = AtomicI32::new(0);
    let events = EventFile::new();
    let (_wire, [mut client, mut server_mac]) = linked(2 * FRAME as usize, [CLIENT_GID, OTHER_GID]);
    let (hellos, heard) = mpsc::channel();
    let granted = protocol::TLShareFlagReadWrite as u32;
    let first = hellos.clone();
    let server = Server::new([
        answering(&hellos, listing(granted, &[SERVER_GID, OTHER_GID])),
        Connection::Refused(libc::EHOSTUNREACH),
        Connection::Open {
            presents: *PRESENTED,
            serve: Box::new(move |stream| {
                assert_eq!(
                    serve_route(stream, &mut server_mac, granted, &first),
                    Ok(())
                );
            }),
        },
    ]);
    let config = config(&server, events.fd(), &stop);
    // SAFETY: a complete configuration with static strings.
    let probe = unsafe { Probe::new(&config) }.unwrap();
    let mut opened = Vec::new();
    let result = probe.run(
        queue::monotonic() + PROBE_SECONDS,
        opener(&mut client, &mut opened, |_| Ok(())),
    );
    server.join();
    assert_eq!(result, Ok(()));
    assert_eq!(opened, [initial(), reopen(), reopen()]);
    assert_eq!(server.calls().len(), 3);
    let listed = heard.recv().unwrap();
    assert_eq!(
        u32_at(&listed, 8) as u64,
        protocol::TLShareFlagAccessQuery as u64 | protocol::TLShareFlagRouteList as u64
    );
    let tried = heard.recv().unwrap();
    assert_eq!(
        u32_at(&tried, 8) as u64,
        protocol::TLShareFlagAccessQuery as u64 | protocol::TLShareFlagRequireRDMA as u64
    );
    assert_eq!(
        (&tried[96..112], &tried[112..128]),
        (&CLIENT_GID[..], &OTHER_GID[..])
    );
    assert_eq!(
        events.text(),
        result_line(
            granted,
            &CLIENT_GID,
            &OTHER_GID,
            "rdma_en7",
            FINGERPRINT.to_bytes(),
            &TRUST,
            &SHARE,
        )
    );
}

/// A stop during an attempt ends the run before the next route is reopened
/// or tried, and nothing is written.
#[test]
fn a_stop_between_routes_ends_the_run() {
    let _clock = freeze();
    let stop = Arc::new(AtomicI32::new(0));
    let events = EventFile::new();
    let (_wire, [mut client, _]) = linked(2 * FRAME as usize, [CLIENT_GID, SERVER_GID]);
    let (hellos, _heard) = mpsc::channel();
    let stopping = Arc::clone(&stop);
    let server = Server::new([
        answering(&hellos, listing(0, &[SERVER_GID, OTHER_GID])),
        Connection::Open {
            presents: *PRESENTED,
            serve: Box::new(move |mut stream| {
                let mut hello = [0; HELLO];
                stream.read_exact(&mut hello).unwrap();
                stopping.store(1, SeqCst);
                // Holds the channel open until the probe gives up on it.
                let _ = stream.read(&mut [0; 1]);
            }),
        },
    ]);
    let config = config(&server, events.fd(), &stop);
    // SAFETY: a complete configuration with static strings.
    let probe = unsafe { Probe::new(&config) }.unwrap();
    let mut opened = Vec::new();
    let result = probe.run(
        queue::monotonic() + PROBE_SECONDS,
        opener(&mut client, &mut opened, |_| Ok(())),
    );
    server.join();
    assert_eq!(
        result,
        Err(Failed::new(libc::EINTR, "the route probe was stopped"))
    );
    assert_eq!(opened, [initial(), reopen()]);
    assert_eq!(server.calls().len(), 2);
    assert_eq!(events.text(), "");
}

/// A budget spent during an attempt ends the run before the next route is
/// reopened or tried: no route was proven, and nothing is written.
#[test]
fn a_spent_budget_between_routes_ends_the_run() {
    let _clock = freeze();
    let stop = AtomicI32::new(0);
    let events = EventFile::new();
    let (_wire, [mut client, _]) = linked(2 * FRAME as usize, [CLIENT_GID, SERVER_GID]);
    let (hellos, _heard) = mpsc::channel();
    let server = Server::new([answering(&hellos, listing(0, &[SERVER_GID, OTHER_GID]))]);
    let config = config(&server, events.fd(), &stop);
    // SAFETY: a complete configuration with static strings.
    let probe = unsafe { Probe::new(&config) }.unwrap();
    let total = queue::monotonic() + 1.;
    let mut opened = Vec::new();
    // The first reopen takes the rest of the budget, so its attempt has no
    // time to connect.
    let spend = |count| {
        if count == 2 {
            advance(total);
        }
        Ok(())
    };
    let result = probe.run(total, opener(&mut client, &mut opened, spend));
    server.join();
    assert_eq!(
        result,
        Err(Failed::new(
            libc::ENODEV,
            "no advertised RDMA route was proven"
        ))
    );
    assert_eq!(opened, [initial(), reopen()]);
    assert_eq!(server.calls().len(), 1);
    assert_eq!(events.text(), "");
}

/// A device that cannot be opened ends the run before any channel opens; a
/// route that cannot be reopened ends it with that errno, and says which.
#[test]
fn a_run_names_the_endpoint_it_could_not_open() {
    let _clock = freeze();
    let stop = AtomicI32::new(0);
    let (_wire, [mut client, _]) = linked(2 * FRAME as usize, [CLIENT_GID, SERVER_GID]);
    let (hellos, _heard) = mpsc::channel();
    let server = Server::new([answering(&hellos, listing(0, &[SERVER_GID]))]);
    let config = config(&server, 0, &stop);
    // SAFETY: a complete configuration with static strings.
    let probe = unsafe { Probe::new(&config) }.unwrap();
    let total = queue::monotonic() + PROBE_SECONDS;
    let mut opened = Vec::new();
    assert_eq!(
        probe.run(
            total,
            opener(&mut client, &mut opened, |_| Err(libc::ENODEV))
        ),
        Err(Failed::new(
            libc::ENODEV,
            "the local RDMA device could not be opened"
        ))
    );
    assert_eq!(opened, [initial()]);
    assert!(server.calls().is_empty());
    let mut opened = Vec::new();
    let refuse_reopen = |count| {
        if count == 2 {
            Err(libc::ENOMEM)
        } else {
            Ok(())
        }
    };
    assert_eq!(
        probe.run(total, opener(&mut client, &mut opened, refuse_reopen)),
        Err(Failed::new(
            libc::ENOMEM,
            "the local RDMA route could not be reopened"
        ))
    );
    assert_eq!(opened, [initial(), reopen()]);
    server.join();
    assert_eq!(server.calls().len(), 1);
}

/// One route, proven as the share server's client: the access query with
/// RDMA required names the exact local and server GIDs, the endpoints cross
/// over the channel, each queue pair moves toward the other's, and the
/// nonce-bound proof crosses over RDMA and comes back accepted. An answer
/// that grants other access than the route list's ends the attempt.
#[test]
fn an_attempt_proves_a_route_as_the_servers_client() {
    let _clock = freeze();
    let stop = AtomicI32::new(0);
    let (_wire, [mut client, mut server_mac]) =
        linked(2 * FRAME as usize, [CLIENT_GID, SERVER_GID]);
    let (hellos, heard) = std::sync::mpsc::channel();
    let granted = protocol::TLShareFlagReadWrite as u32;
    let server_qp = server_mac.qp();
    let proved = Arc::new(Mutex::new(None));
    let result = Arc::clone(&proved);
    let first = hellos.clone();
    let server = Server::new([
        Connection::Open {
            presents: *PRESENTED,
            serve: Box::new(move |stream| {
                let proof = serve_route(stream, &mut server_mac, granted, &first);
                *result.lock().unwrap() = Some(proof);
            }),
        },
        answering(&hellos, |hello| answer(hello, 0).to_vec()),
    ]);
    let config = config(&server, 0, &stop);
    // SAFETY: a complete configuration with static strings.
    let probe = unsafe { Probe::new(&config) }.unwrap();
    let mut hello = hello(
        &config,
        protocol::TLShareFlagAccessQuery as u64 | protocol::TLShareFlagRequireRDMA as u64,
    );
    hello[96..112].copy_from_slice(&CLIENT_GID);
    hello[112..128].copy_from_slice(&SERVER_GID);
    let endpoint = client.endpoint();
    let deadline = queue::monotonic() + ATTEMPT_SECONDS;
    assert_eq!(probe.attempt(&endpoint, &hello, granted, deadline), Ok(()));
    assert_eq!(heard.recv().unwrap(), hello);
    assert_eq!(
        moves(client.qp()),
        [(ibv::IBV_QPS_RTR, server_qp), (ibv::IBV_QPS_RTS, 0)]
    );
    assert_eq!(
        moves(server_qp),
        [(ibv::IBV_QPS_RTR, client.qp()), (ibv::IBV_QPS_RTS, 0)]
    );
    assert_eq!(
        probe.attempt(
            &endpoint,
            &hello,
            granted,
            queue::monotonic() + ATTEMPT_SECONDS
        ),
        Err(libc::EACCES)
    );
    drop(endpoint);
    server.join();
    assert_eq!(*proved.lock().unwrap(), Some(Ok(())));
}
/// The share server's side of one route: it answers the hello, then
/// exchanges endpoints and runs the proof as the server, and accepts. Its
/// thread's clock stands still too, so its waits last until the probe
/// answers.
fn serve_route(
    stream: UnixStream,
    mac: &mut Mac,
    granted: u32,
    hellos: &std::sync::mpsc::Sender<[u8; HELLO]>,
) -> Result<(), c_int> {
    let _clock = freeze();
    let io = ChannelIo::complete(&SOCKETS).unwrap();
    let stop = AtomicI32::new(0);
    let link = Link {
        io: &io,
        channel: Socket::new(stream.into(), &[b'c'; 64], b"").into_channel(),
        stop: &stop,
    };
    let deadline = queue::monotonic() + ATTEMPT_SECONDS;
    let mut hello = [0; HELLO];
    link.read(&mut hello, deadline)?;
    hellos.send(hello).unwrap();
    link.write(&answer(&hello, granted), deadline)?;
    let endpoint = mac.endpoint();
    let mut proof = [0; 80];
    // SAFETY: the test's own endpoint and live link.
    unsafe {
        server_route::over(
            (&raw const link).cast_mut().cast(),
            &LINK,
            &endpoint.view,
            &endpoint.fence,
            &endpoint.peer,
            &hello,
            deadline,
            None,
            |route| {
                route.exchange(true)?;
                route.prove(true, &mut proof)
            },
        )
    }?;
    put_u32(&mut proof, 8, protocol::TLShareRDMAProofAccepted as u32);
    link.write(&proof, deadline)
}

/// The export refuses an incomplete configuration, and fails when the
/// device cannot be opened, naming why on standard error.
#[test]
fn the_export_refuses_what_it_cannot_run() {
    let stop = AtomicI32::new(0);
    let server = Server::default();
    let run = |config: *const Config| {
        let mut failure = [0 as c_char; 128];
        // SAFETY: the configuration or null, and a writable buffer.
        let error = unsafe { RotorFSRouteProbeRun(config, failure.as_mut_ptr(), failure.len()) };
        // SAFETY: the export terminated what it wrote.
        let text = unsafe { CStr::from_ptr(failure.as_ptr()) };
        (error, text.to_str().unwrap().to_owned())
    };
    let invalid = (libc::EINVAL, "invalid route probe configuration".to_owned());
    assert_eq!(run(ptr::null()), invalid);
    let mut incomplete = config(&server, 0, &stop);
    incomplete.share = [0; 16];
    assert_eq!(run(ptr::from_ref(&incomplete)), invalid);
    // No made-up devices are installed on this thread, so the device list
    // cannot be read, and no channel is opened.
    let _creation = CREATION.lock().unwrap_or_else(PoisonError::into_inner);
    let complete = config(&server, 0, &stop);
    let mut result = None;
    let written = stderr_of(|| result = Some(run(ptr::from_ref(&complete))));
    assert!(written.contains("ibv_get_device_list failed\n"));
    assert_eq!(
        result.unwrap(),
        (
            libc::ENODEV,
            "the local RDMA device could not be opened".to_owned()
        )
    );
    assert!(server.calls().is_empty());
}
