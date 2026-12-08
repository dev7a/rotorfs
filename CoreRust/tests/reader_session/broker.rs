//! A credential broker in this process: a container in a mkdtemp directory
//! with the Agent's layout, `<container>/b/<six letters or digits>/s` per
//! socket, and a thread accepting on each socket. The reader's broker client
//! checks the container, the socket and this process as its peer exactly as
//! it checks the Agent's. A credential request asks the installed spy's
//! responder; the connection a credential is sent on is the channel it
//! carries, which the responder's share server serves. A refusal takes the
//! request and closes the connection unanswered, as the Agent's does.
//!
//! A credential can name a folder the Agent's part of this binary attached
//! to a link (agent.rs). Its response then carries the folder's region and
//! the link's ID, and the connection it is sent on becomes the local end of
//! a relay bound to the folder, as the Agent's is: the share server serves
//! the relay's remote end.
use crate::{
    agent::{Folder, Route},
    big_endian::{put_u32, put_u64, u32_at},
    hooks::HANDLED,
};
use rotorfs_core::broker::{
    TLConnectionBrokerFlagInitialTCP, TLConnectionBrokerFlagReadWrite,
    TLConnectionBrokerProtocolVersion, TLConnectionBrokerReadOnlyIntentMagic,
    TLConnectionBrokerReadWriteIntentMagic, TLConnectionBrokerResponseMagic,
    TLConnectionBrokerResponseWire, TLConnectionBrokerResumeReportMagic,
    TLConnectionBrokerSocketPathBytes, TLConnectionBrokerTerminalMagic,
};
use std::{
    collections::HashMap,
    fs,
    io::{Read, Write},
    mem::offset_of,
    os::unix::{
        ffi::OsStrExt,
        fs::PermissionsExt,
        net::{UnixListener, UnixStream},
    },
    path::PathBuf,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicUsize, Ordering},
    },
    thread,
};

/// A credential the broker hands out, as its response carries it.
#[derive(Clone)]
pub(crate) struct Credential {
    pub(crate) name: Vec<u8>,
    pub(crate) trust: [u8; 16],
    pub(crate) share: [u8; 16],
    pub(crate) writable: bool,
    pub(crate) tcp: bool,
    pub(crate) address: Vec<u8>,
    pub(crate) host: Vec<u8>,
    pub(crate) device: Vec<u8>,
    pub(crate) client: [u8; 16],
    pub(crate) server: [u8; 16],
    pub(crate) lanes: Vec<Vec<u8>>,
    pub(crate) metadata: Vec<u8>,
    /// The write lanes' broker sockets, one for each read lane or none.
    pub(crate) writers: Vec<Vec<u8>>,
    /// The folder the Agent attached for an RDMA lane, whose region and
    /// link the response names; none for authenticated TCP and for a
    /// metadata sibling, which carry no cells, and for a credential a case
    /// leaves without one.
    pub(crate) folder: Option<Folder>,
}
impl Credential {
    /// Authenticated TCP to the share `share` of trust `trust`, writable.
    pub(crate) fn tcp(trust: [u8; 16], share: [u8; 16], name: &[u8]) -> Self {
        Self {
            name: name.to_vec(),
            trust,
            share,
            writable: true,
            tcp: true,
            address: Vec::new(),
            host: b"peer.local".to_vec(),
            device: Vec::new(),
            client: [0; 16],
            server: [0; 16],
            lanes: Vec::new(),
            metadata: Vec::new(),
            writers: Vec::new(),
            folder: None,
        }
    }
    /// RDMA over the test route, writable.
    pub(crate) fn rdma(trust: [u8; 16], share: [u8; 16], name: &[u8]) -> Self {
        Self {
            address: b"127.0.0.1".to_vec(),
            host: Vec::new(),
            device: b"rdma_test".to_vec(),
            client: crate::core::CLIENT_GID,
            server: crate::core::SERVER_GID,
            tcp: false,
            ..Self::tcp(trust, share, name)
        }
    }
    /// RDMA over the route of read lane `index`: its own device, link-local
    /// address and GIDs.
    pub(crate) fn lane(trust: [u8; 16], share: [u8; 16], index: u8) -> Self {
        let (client, server) = crate::peer::lane_gids(index);
        Self {
            address: format!("fe80::1%en{}", index + 7).into_bytes(),
            device: format!("rdma_en{}", index + 7).into_bytes(),
            client,
            server,
            ..Self::rdma(trust, share, b"Test")
        }
    }
    /// The RDMA route the credential names, which the Agent attaches the
    /// lane's folder over.
    pub(crate) fn route(&self) -> Route {
        Route {
            device: self.device.clone(),
            client: self.client,
            server: self.server,
        }
    }
    fn wire(&self) -> Vec<u8> {
        let mut wire = vec![0; size_of::<TLConnectionBrokerResponseWire>()];
        let put16 = |wire: &mut [u8], at: usize, value: usize| {
            wire[at..at + 2].copy_from_slice(&(value as u16).to_be_bytes())
        };
        let text = |wire: &mut [u8], at: usize, value: &[u8]| {
            wire[at..at + value.len()].copy_from_slice(value)
        };
        put_u32(&mut wire, 0, TLConnectionBrokerResponseMagic as u32);
        put_u32(&mut wire, 4, TLConnectionBrokerProtocolVersion as u32);
        let flags = if self.writable {
            TLConnectionBrokerFlagReadWrite
        } else {
            0
        } | if self.tcp {
            TLConnectionBrokerFlagInitialTCP
        } else {
            0
        };
        put_u32(&mut wire, 12, flags as u32);
        put16(&mut wire, 16, 7001);
        put16(&mut wire, 18, self.address.len());
        put16(&mut wire, 20, self.host.len());
        put16(&mut wire, 22, self.device.len());
        put_u32(&mut wire, 24, self.name.len() as u32);
        text(
            &mut wire,
            offset_of!(TLConnectionBrokerResponseWire, address),
            &self.address,
        );
        text(
            &mut wire,
            offset_of!(TLConnectionBrokerResponseWire, fallbackHost),
            &self.host,
        );
        text(
            &mut wire,
            offset_of!(TLConnectionBrokerResponseWire, deviceName),
            &self.device,
        );
        text(
            &mut wire,
            offset_of!(TLConnectionBrokerResponseWire, shareName),
            &self.name,
        );
        text(
            &mut wire,
            offset_of!(TLConnectionBrokerResponseWire, trustID),
            &self.trust,
        );
        text(
            &mut wire,
            offset_of!(TLConnectionBrokerResponseWire, shareID),
            &self.share,
        );
        text(
            &mut wire,
            offset_of!(TLConnectionBrokerResponseWire, clientGID),
            &self.client,
        );
        text(
            &mut wire,
            offset_of!(TLConnectionBrokerResponseWire, serverGID),
            &self.server,
        );
        for (index, lane) in self.lanes.iter().enumerate() {
            text(
                &mut wire,
                offset_of!(TLConnectionBrokerResponseWire, readLaneSockets)
                    + index * TLConnectionBrokerSocketPathBytes as usize,
                lane,
            );
        }
        put_u32(
            &mut wire,
            offset_of!(TLConnectionBrokerResponseWire, readLaneCount),
            (self.lanes.len() as u64 + 1) as u32,
        );
        text(
            &mut wire,
            offset_of!(TLConnectionBrokerResponseWire, metadataSocket),
            &self.metadata,
        );
        for (index, writer) in self.writers.iter().enumerate() {
            text(
                &mut wire,
                offset_of!(TLConnectionBrokerResponseWire, writeLaneSockets)
                    + index * TLConnectionBrokerSocketPathBytes as usize,
                writer,
            );
        }
        put_u32(
            &mut wire,
            offset_of!(TLConnectionBrokerResponseWire, writeLaneCount),
            self.writers.len() as u32,
        );
        if let Some(folder) = &self.folder {
            let region = folder.region();
            text(
                &mut wire,
                offset_of!(TLConnectionBrokerResponseWire, regionName),
                &region.name,
            );
            put_u64(
                &mut wire,
                offset_of!(TLConnectionBrokerResponseWire, regionBytes),
                region.bytes,
            );
            text(
                &mut wire,
                offset_of!(TLConnectionBrokerResponseWire, linkID),
                &region.link,
            );
        }
        wire
    }
}
/// What a credential request asked for.
pub(crate) struct Ask {
    pub(crate) socket: String,
    pub(crate) write: bool,
}
/// The share server for a credential's channel.
pub(crate) type Server = Box<dyn FnOnce(UnixStream) + Send>;
/// What the broker answers a credential request with: a credential and the
/// share server for the channel it carries, or None for a refusal. Without a
/// server the channel is held until the reader closes it.
pub(crate) type Responder = Box<dyn FnMut(&Ask) -> Option<(Credential, Option<Server>)> + Send>;
/// The broker's view of one case: the connection every request names, the
/// reports and requests it counts, an observer that runs while the reader
/// waits on its terminal report, and the credentials it hands out.
pub(crate) struct Spy {
    connection: Option<[u8; 16]>,
    terminal: AtomicUsize,
    credentials: AtomicUsize,
    outcomes: [AtomicUsize; 4],
    pub(crate) observer: Option<Box<dyn Fn() + Send + Sync>>,
    responder: Mutex<Option<Responder>>,
}
impl Spy {
    pub(crate) fn new(connection: [u8; 16]) -> Self {
        Self {
            connection: Some(connection),
            terminal: AtomicUsize::new(0),
            credentials: AtomicUsize::new(0),
            outcomes: Default::default(),
            observer: None,
            responder: Mutex::new(None),
        }
    }
    pub(crate) fn respond(
        &self,
        responder: impl FnMut(&Ask) -> Option<(Credential, Option<Server>)> + Send + 'static,
    ) {
        *self.responder.lock().unwrap() = Some(Box::new(responder));
    }
    pub(crate) fn terminal(&self) -> usize {
        self.terminal.load(Ordering::SeqCst)
    }
    pub(crate) fn credentials(&self) -> usize {
        self.credentials.load(Ordering::SeqCst)
    }
    pub(crate) fn outcome(&self, outcome: u64) -> usize {
        self.outcomes[outcome as usize].load(Ordering::SeqCst)
    }
    pub(crate) fn outcomes(&self) -> usize {
        self.outcomes.iter().map(|o| o.load(Ordering::SeqCst)).sum()
    }
}
pub(crate) static SPY: Mutex<Option<Arc<Spy>>> = Mutex::new(None);
/// Installs `spy` for a case and returns it.
pub(crate) fn install(spy: Spy) -> Arc<Spy> {
    let spy = Arc::new(spy);
    *SPY.lock().unwrap() = Some(Arc::clone(&spy));
    spy
}
fn current_spy() -> Option<Arc<Spy>> {
    SPY.lock().unwrap().clone()
}
/// The container and the broker sockets bound in it.
pub(crate) struct Broker {
    pub(crate) container: PathBuf,
    /// The container's broker root as Foundation spells it.
    pub(crate) root: Vec<u8>,
    sockets: Mutex<HashMap<String, Vec<u8>>>,
}
pub(crate) static BROKER: OnceLock<Broker> = OnceLock::new();
pub(crate) fn broker() -> &'static Broker {
    BROKER.get_or_init(|| {
        let mut template = b"/private/tmp/rotorfs-reader.XXXXXX\0".to_vec();
        // SAFETY: a writable terminated template.
        assert!(!unsafe { libc::mkdtemp(template.as_mut_ptr().cast()) }.is_null());
        template.pop();
        let container = PathBuf::from(std::ffi::OsStr::from_bytes(&template));
        let root = container.join("b");
        fs::create_dir(&root).unwrap();
        fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
        // Foundation standardizes /private/tmp to /tmp, where both exist.
        let root = root.as_os_str().as_bytes()["/private".len()..].to_vec();
        Broker {
            container,
            root,
            sockets: Mutex::new(HashMap::new()),
        }
    })
}
impl Broker {
    /// The socket named `name`, six letters or digits, bound and served on
    /// first use.
    pub(crate) fn socket(&self, name: &str) -> Vec<u8> {
        assert_eq!(name.len(), 6);
        let mut sockets = self.sockets.lock().unwrap();
        if let Some(path) = sockets.get(name) {
            return path.clone();
        }
        let directory = self.container.join("b").join(name);
        fs::create_dir(&directory).unwrap();
        fs::set_permissions(&directory, fs::Permissions::from_mode(0o700)).unwrap();
        let path = directory.join("s");
        let listener = UnixListener::bind(&path).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        let socket = name.to_owned();
        thread::spawn(move || {
            for client in listener.incoming() {
                handle(client.unwrap(), &socket);
            }
        });
        let bytes = path.as_os_str().as_bytes().to_vec();
        sockets.insert(name.to_owned(), bytes.clone());
        bytes
    }
}
/// Holds a channel until its reader lets it go.
fn hold(mut stream: UnixStream) {
    thread::spawn(move || {
        let mut byte = [0u8; 1];
        while matches!(stream.read(&mut byte), Ok(1)) {}
    });
}
/// One exchange on a broker socket: a request, counted, answered and
/// handled. A connection that ends before its request was abandoned by its
/// reader: no write waits on it.
fn handle(mut client: UnixStream, socket: &str) {
    let mut request = [0u8; 28];
    if client.read_exact(&mut request[..24]).is_err() {
        return;
    }
    let magic = u32_at(&request, 0) as u64;
    assert_eq!(
        u32_at(&request, 4) as u64,
        TLConnectionBrokerProtocolVersion as u64
    );
    let connection: [u8; 16] = request[8..24].try_into().unwrap();
    let spy = current_spy();
    if let Some(expected) = spy.as_ref().and_then(|spy| spy.connection) {
        assert_eq!(connection, expected, "the request names the connection");
    }
    if magic == TLConnectionBrokerResumeReportMagic as u64 {
        client.read_exact(&mut request[24..28]).unwrap();
        let outcome = u32_at(&request, 24) as usize;
        assert!(outcome < 4);
        if let Some(spy) = &spy {
            spy.outcomes[outcome].fetch_add(1, Ordering::SeqCst);
        }
    } else if magic == TLConnectionBrokerTerminalMagic as u64 {
        if let Some(spy) = &spy {
            spy.terminal.fetch_add(1, Ordering::SeqCst);
            if let Some(observer) = &spy.observer {
                observer();
            }
        }
    } else {
        let write = magic == TLConnectionBrokerReadWriteIntentMagic as u64;
        assert!(write || magic == TLConnectionBrokerReadOnlyIntentMagic as u64);
        let answer = spy.as_ref().and_then(|spy| {
            spy.credentials.fetch_add(1, Ordering::SeqCst);
            let ask = Ask {
                socket: socket.to_owned(),
                write,
            };
            spy.responder
                .lock()
                .unwrap()
                .as_mut()
                .and_then(|responder| responder(&ask))
        });
        let Some((credential, server)) = answer else {
            HANDLED.signal();
            drop(client);
            return;
        };
        let sent = client.write_all(&credential.wire()).is_ok();
        HANDLED.signal();
        // The channel of a folder the Agent attached passes the Agent's
        // relay, which binds the folder as the server's config passes.
        let client = match &credential.folder {
            Some(folder) if sent => folder.relay(client),
            _ => client,
        };
        match server {
            Some(server) if sent => {
                thread::spawn(move || server(client));
            }
            _ => hold(client),
        }
        return;
    }
    drop(client);
    HANDLED.signal();
}
