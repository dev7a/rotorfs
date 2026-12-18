//! The host's entry points for a folder's link (Core/RotorFSCore.h), end to
//! end, on the two Macs of link_hello_tests.rs: the Agent attaches a folder
//! with RotorFSLinkAttach, binds it with RotorFSLinkBind to the config a
//! share's server answered the folder's attaching hello with, and lets it go
//! with RotorFSLinkDetach, and the test plays the folder's extension on its
//! own mapping of the folder's region.
//!
//! An attach here runs `link_client::attach`, which is RotorFSLinkAttach for
//! a registry and a queue pair of the test's own: the entry point itself
//! keeps its links in the process's registry and creates its queue pair on a
//! device, and so is called only where it makes no link. The host's connect
//! is a C function, as the Agent's is, that opens a made-up TLS channel to a
//! share's port. A relay that binds a folder as its config passes is in
//! relay_bound_tests.rs.
use super::*;
use crate::{
    cells::port_rig::fresh,
    link_client::{
        RotorFSLinkAttach, RotorFSLinkBind, RotorFSLinkDetach, RotorFSLinkProved, RotorFSLinkWake,
    },
    relay,
};
use std::{
    io::Write,
    os::{fd::IntoRawFd, unix::net::UnixStream},
    sync::Barrier,
};

/// The address and port of a share, as a host's connect is given them.
const ADDRESS: &CStr = c"fe80::2%en7";
const SHARE_PORT: u16 = 49152;
/// The client's RDMA device.
const DEVICE: &CStr = c"rdma_en7";
/// The fingerprint the host pins, as text: `PINNED`.
const PINNED_TEXT: &CStr = c"0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef";
const _: () = assert!(PINNED_TEXT.to_bytes().len() == PINNED.len());

/// The host's connect: its context is this.
struct Dialer<'a, 'scope, 'env> {
    /// The share's port its channels reach, or none: the connect then
    /// fails with `refusal`.
    port: Option<&'a Port<'scope, 'env>>,
    refusal: c_int,
    /// The milliseconds its connect is given: the two seconds a link's
    /// connect has, or what the attach's deadline leaves of them.
    timeout: c_int,
    asked: AtomicUsize,
}
impl<'a, 'scope, 'env> Dialer<'a, 'scope, 'env> {
    fn through(port: &'a Port<'scope, 'env>) -> Self {
        Self {
            port: Some(port),
            refusal: 0,
            timeout: 2000,
            asked: AtomicUsize::new(0),
        }
    }
    /// How often the host was asked for a channel.
    fn asked(&self) -> usize {
        self.asked.load(Relaxed)
    }
}
impl Dialer<'static, 'static, 'static> {
    /// A connect that opens no channel, and reports `refusal`.
    fn refusing(refusal: c_int) -> Self {
        Self {
            port: None,
            refusal,
            timeout: 2000,
            asked: AtomicUsize::new(0),
        }
    }
}
/// What RotorFSLinkConfig.connect is given: the share's address and port,
/// the pinned fingerprint, and what is left of the two seconds a link's
/// connect has, or of the attach's deadline, on a clock that stands still.
unsafe extern "C" fn dial(
    context: *mut c_void,
    address: *const c_char,
    port: u16,
    fingerprint: *const c_char,
    timeout: c_int,
    error: *mut c_int,
) -> *mut c_void {
    // SAFETY: the configuration's context, which its test keeps, and its
    // terminated strings.
    let (dialer, address, fingerprint) = unsafe {
        (
            &*context.cast::<Dialer<'_, '_, '_>>(),
            CStr::from_ptr(address),
            CStr::from_ptr(fingerprint),
        )
    };
    dialer.asked.fetch_add(1, Relaxed);
    assert_eq!(
        (address, port, fingerprint),
        (ADDRESS, SHARE_PORT, PINNED_TEXT)
    );
    assert_eq!(timeout, dialer.timeout);
    match dialer.port {
        Some(port) => port.connect().unwrap(),
        None => {
            // SAFETY: the caller's exclusive error output.
            unsafe { *error = dialer.refusal };
            ptr::null_mut()
        }
    }
}

/// The configuration of an attach of a folder of `server`'s share, whose
/// region is to be `name`, over the route of `macs`.
fn asking(
    macs: &Macs,
    server: &Server,
    name: &CStr,
    dialer: &Dialer<'_, '_, '_>,
    stop: &AtomicI32,
) -> link_client::Config {
    link_client::Config {
        address: ADDRESS.as_ptr(),
        port: SHARE_PORT,
        device: DEVICE.as_ptr(),
        peer_fingerprint: PINNED_TEXT.as_ptr(),
        local_gid: macs.gids[CLIENT],
        remote_gid: macs.gids[SERVER],
        trust: identity().trust,
        share: server.share,
        region_name: name.as_ptr(),
        channel_io: &TLS,
        context: ptr::from_ref(dialer).cast_mut().cast(),
        connect: Some(dial),
        stop,
        deadline: 0.,
    }
}
/// RotorFSLinkAttach in the client's registry of `macs`: a link that is
/// made takes the queue pair `open` hands out, the client's end of a cable.
fn attach(
    macs: &Macs,
    config: &link_client::Config,
    open: impl FnOnce() -> endpoint::Setup,
) -> Result<link_client::Attached, c_int> {
    // This thread's raw clock stands still while it attaches, so no step
    // of a link hello reaches its deadline.
    let _clock = clock_hooks::arm(|| 500., None);
    // SAFETY: a complete configuration whose pointers the caller keeps.
    unsafe {
        link_client::attach(macs.client, config, |device, gid| {
            assert_eq!((device, gid), (DEVICE, &macs.gids[CLIENT]));
            open()
        })
    }
}
/// No queue pair: the attach must find its link up.
fn found() -> endpoint::Setup {
    unreachable!("the link is up: no queue pair is created")
}

/// One folder the Agent attached through the entry points: its attachment
/// as the host holds it, the ID of its link, and the extension's side,
/// which the test plays (`Folder`, with no attachment of its own).
struct Mounted {
    folder: *const link_client::Attachment,
    link_id: [u8; 16],
    scripted: Folder,
}
impl Mounted {
    /// Attaches a folder of `server`'s share, and maps its region as its
    /// extension does, by the name and the length its credential carries,
    /// before it sends its hello.
    fn new(
        macs: &Macs,
        dialer: &Dialer<'_, '_, '_>,
        server: &Server,
        open: impl FnOnce() -> endpoint::Setup,
    ) -> Result<Self, c_int> {
        let name = fresh();
        let stop = AtomicI32::new(0);
        let attached = attach(macs, &asking(macs, server, &name, dialer, &stop), open)?;
        assert!(!attached.folder.is_null());
        assert_eq!(attached.region_bytes, region::TLRegionBytes as u64);
        let extension = Region::open(&name, attached.region_bytes as usize).unwrap();
        assert_eq!(extension.state(), PENDING);
        let link = macs.up(CLIENT).expect("the client's link");
        assert_eq!(link.id(), &attached.link_id);
        assert_ne!(attached.link_id, [0; 16]);
        Ok(Self {
            folder: attached.folder,
            link_id: attached.link_id,
            scripted: Folder {
                attachment: None,
                extension,
                name,
                link,
                last: Cell::new(100),
                cursor: Cell::new(0),
            },
        })
    }
    /// RotorFSLinkBind with `config`.
    fn bind(&self, config: &[u8]) -> c_int {
        // SAFETY: the folder's live attachment and the config's bytes.
        unsafe { RotorFSLinkBind(self.folder, config.as_ptr(), config.len()) }
    }
    /// Runs the connection of the folder's attaching hello to `server`,
    /// whose share's file is `file`, and binds the folder to the config the
    /// server answered, as the Agent does when it sees the config pass:
    /// the session, once it is accepted.
    fn session<'scope>(
        &self,
        macs: &Macs,
        scope: &'scope thread::Scope<'scope, '_>,
        server: &(Arc<Server>, Reference),
        name: &str,
        file: &[u8],
    ) -> Attached<'scope> {
        let server = (Arc::clone(&server.0), server.1);
        let attached = Attached::on(scope, macs.server, server, name, file, |server| {
            macs.attaching(server, self.link_id)
        });
        let (status, channel, link) = attached.config();
        assert_eq!((status, link), (0, self.link_id));
        let config = attached.shared.world().replies[0].clone();
        assert_eq!(self.bind(&config), 0);
        assert_eq!(self.scripted.state(), (ATTACHED, 0));
        assert_eq!(self.scripted.extension.channel(), channel);
        assert!(!self.scripted.linked());
        attached.accepted();
        attached
    }
    /// RotorFSLinkDetach, once.
    fn detach(&self) {
        // SAFETY: the reference the attach handed out, given back once.
        unsafe { RotorFSLinkDetach(self.folder) };
    }
}

/// The route the client's Agent has proved to the peer `fingerprint` from
/// `device`, in its registry.
fn route(macs: &Macs, fingerprint: &[u8], device: &CStr) -> Option<links::Key> {
    link_client::route(macs.client, fingerprint, device)
}

/// An attach makes the link when none is up: the host is asked for one
/// channel, the link hello runs on it, and the attachment carries the ID
/// the server drew and the length of the folder's region, which the
/// extension maps by its name. The route is then proved for a probe that
/// names the peer and the device, and for no other peer, device or
/// registry. A second attach, for a folder of another share of the peer,
/// finds the link: no channel is opened, and no queue pair created.
///
/// Each folder's extension then sends its attaching hello to its share's
/// server, and the Agent binds the folder to the config that server
/// answered. Both folders read at once, each its own file, through the one
/// link. A folder's detach leaves the link to the other, and the last
/// detach retires it: its queue pair is destroyed, the route is no longer
/// proved, and no name or thread is left.
#[test]
fn an_attach_makes_the_link_once_and_its_folders_read_through_it() {
    let (one, two) = (other(), file());
    let macs = Macs::new(QUICK, [LOW, HIGH]);
    let mut cable = Cable::new();
    let (first, second) = (linking(TRUSTED), linking(TRUSTED));
    thread::scope(|scope| {
        let served = cable.queue_pair(SERVER, &HIGH);
        let admit = Admit::As(first.1);
        let port = Port::new(scope, macs.server, &first.0, admit, Some(served));
        let dialer = Dialer::through(&port);
        assert_eq!(route(&macs, PINNED, DEVICE), None);
        let made = cable.queue_pair(CLIENT, &LOW);
        let a = Mounted::new(&macs, &dialer, &first.0, || made).unwrap();
        assert_eq!(dialer.asked(), 1);
        assert_eq!(port.join().len(), 1);
        let link = macs.up(CLIENT).unwrap();
        let served = macs.up(SERVER).expect("the server's end");
        assert_eq!((link.id(), served.id()), (&a.link_id, &a.link_id));
        assert!(a.scripted.linked());

        // The route is proved, for this peer on this device.
        assert_eq!(route(&macs, PINNED, DEVICE), Some(macs.key(CLIENT)));
        assert_eq!(route(&macs, PRESENTED, DEVICE), Some(macs.key(CLIENT)));
        assert_eq!(route(&macs, PINNED, c"rdma_en8"), None);
        assert_eq!(route(&macs, &[b'f'; 64], DEVICE), None);
        assert_eq!(route(&macs, &PINNED[..63], DEVICE), None);
        assert_eq!(link_client::route(macs.server, PINNED, DEVICE), None);

        // The second folder, of another share: the link is found.
        let b = Mounted::new(&macs, &dialer, &second.0, found).unwrap();
        assert_eq!((dialer.asked(), port.connects()), (1, 0));
        assert_eq!(b.link_id, a.link_id);
        assert_ne!(b.folder, a.folder);
        // A region name that exists is refused, and nothing changes: the
        // name stays the first folder's, and the link stays.
        let stop = AtomicI32::new(0);
        let taken = asking(&macs, &first.0, &a.scripted.name, &dialer, &stop);
        assert_eq!(attach(&macs, &taken, found).err(), Some(libc::EEXIST));
        assert!(a.scripted.linked());
        assert_eq!((dialer.asked(), link.retired()), (1, None));

        let mut session_a = a.session(&macs, scope, &first, "entry-first", &one);
        let mut session_b = b.session(&macs, scope, &second, "entry-second", &two);
        assert_eq!(
            (
                a.scripted.extension.channel(),
                b.scripted.extension.channel()
            ),
            (macs.first(), macs.first() + 2)
        );
        let (read_a, read_b) = (reader(&session_a), reader(&session_b));
        // Both folders with requests open at once.
        let stream = b.scripted.reading(0, read_b, 9, 3 * MIB + 5);
        let batch = a.scripted.batching(0, &entries(read_a, 70_000, 6));
        let beside = a.scripted.batching(1, &entries(read_a, 0, 2));
        a.scripted.holds(&batch, &one);
        b.scripted.holds(&stream, &two);
        a.scripted.holds(&beside, &one);
        // A bound folder is bound once.
        assert_eq!(a.bind(&naming(&a.link_id, 8)), libc::EALREADY);
        assert_eq!(a.scripted.extension.channel(), macs.first());

        // The first folder goes, and its session: the link and the other
        // folder stay.
        a.detach();
        assert_eq!(a.scripted.state(), (DETACHED, 0));
        session_a.hangup();
        session_a.join();
        assert_eq!((link.retired(), served.retired()), (None, None));
        let read = b.scripted.reading(1, read_b, MIB, MIB + 1);
        b.scripted.holds(&read, &two);
        assert_eq!(route(&macs, PINNED, DEVICE), Some(macs.key(CLIENT)));
        b.detach();
        assert_eq!(b.scripted.state(), (DETACHED, 0));
        assert_eq!(link.retired(), Some(libc::ENOTCONN));
        assert_eq!(route(&macs, PINNED, DEVICE), None);
        assert!(macs.up(CLIENT).is_none());
        ended(&link, &cable, CLIENT);
        session_b.hangup();
        session_b.join();
        assert_eq!(served.retired(), Some(libc::ENOTCONN));
        ended(&served, &cable, SERVER);
        assert!(!a.scripted.linked() && !b.scripted.linked());
    });
}

/// A server that lost its end of a link answers an attaching hello that
/// names it with ESTALE. The bind of that config fails its folder, and
/// retires the client's end too: the link is of no use to the folder that
/// was on it, whose region reads lost, and the route is no longer proved.
/// The bind answers the same again. The next attach makes a new link, with
/// a link hello on a new channel, under a new ID, and its folder reads.
#[test]
fn a_bind_that_finds_the_link_gone_retires_it_and_the_next_attach_makes_one() {
    let file = other();
    let macs = Macs::new(QUICK, [LOW, HIGH]);
    let (mut old, mut new) = (Cable::new(), Cable::new());
    let (first, second, third) = (linking(TRUSTED), linking(TRUSTED), linking(TRUSTED));
    thread::scope(|scope| {
        let served = old.queue_pair(SERVER, &HIGH);
        let admit = Admit::As(first.1);
        let port = Port::new(scope, macs.server, &first.0, admit, Some(served));
        let dialer = Dialer::through(&port);
        let made = old.queue_pair(CLIENT, &LOW);
        let a = Mounted::new(&macs, &dialer, &first.0, || made).unwrap();
        assert_eq!(port.join().len(), 1);
        let (lost, stale) = (macs.up(CLIENT).unwrap(), macs.up(SERVER).unwrap());
        let mut session_a = a.session(&macs, scope, &first, "entry-stale-first", &file);
        let read = a.scripted.reading(0, reader(&session_a), 0, MIB);
        a.scripted.holds(&read, &file);

        // The server's end goes, alone: its session ends as one whose lane
        // failed, and the client's end is still up.
        stale.retire(libc::EIO);
        session_a.join();
        ended(&stale, &old, SERVER);
        assert_eq!(lost.retired(), None);
        assert_eq!(route(&macs, PINNED, DEVICE), Some(macs.key(CLIENT)));

        // The next folder's attach finds the client's end, and its
        // extension names the link the server no longer has.
        let b = Mounted::new(&macs, &dialer, &second.0, found).unwrap();
        assert_eq!((b.link_id, dialer.asked()), (a.link_id, 1));
        let server = (Arc::clone(&second.0), second.1);
        let mut refused =
            Attached::on(scope, macs.server, server, "entry-stale", &file, |server| {
                macs.attaching(server, b.link_id)
            });
        assert_eq!(refused.config(), (libc::ESTALE as u32, 0, [0; 16]));
        let config = refused.shared.world().replies[0].clone();
        assert_eq!(b.bind(&config), libc::ESTALE);
        refused.join();
        assert_eq!(b.scripted.state(), (FAILED, libc::ESTALE as u32));
        assert!(!b.scripted.linked());
        assert_eq!(lost.retired(), Some(libc::ESTALE));
        assert_eq!(a.scripted.state(), (LOST, libc::ESTALE as u32));
        assert_eq!(route(&macs, PINNED, DEVICE), None);
        assert!(macs.up(CLIENT).is_none());
        assert_eq!(b.bind(&config), libc::ESTALE);
        assert_eq!(b.bind(&naming(&b.link_id, 4)), libc::ESTALE);
        // The old queue pair goes once the folder that was bound lets go.
        b.detach();
        a.detach();
        ended(&lost, &old, CLIENT);

        // The link is made again, at another share's port.
        let served = new.queue_pair(SERVER, &HIGH);
        let admit = Admit::As(third.1);
        let port = Port::new(scope, macs.server, &third.0, admit, Some(served));
        let dialer = Dialer::through(&port);
        let made = new.queue_pair(CLIENT, &LOW);
        let c = Mounted::new(&macs, &dialer, &third.0, || made).unwrap();
        assert_eq!(dialer.asked(), 1);
        assert_eq!(port.join().len(), 1);
        assert_ne!(c.link_id, a.link_id);
        let (link, served) = (macs.up(CLIENT).unwrap(), macs.up(SERVER).unwrap());
        assert!(!Arc::ptr_eq(&link, &lost));
        assert_eq!(route(&macs, PINNED, DEVICE), Some(macs.key(CLIENT)));
        let mut session_c = c.session(&macs, scope, &third, "entry-stale-again", &file);
        let read = c.scripted.reading(0, reader(&session_c), 4096, 2 * MIB);
        c.scripted.holds(&read, &file);
        assert_eq!((link.retired(), served.retired()), (None, None));
        c.detach();
        ended(&link, &new, CLIENT);
        session_c.hangup();
        session_c.join();
        ended(&served, &new, SERVER);
    });
}

/// A server answers ESTALE only about a link it has not. A hello it refuses
/// for a reason of its folder's own is answered with that reason: EACCES
/// for a peer that is no longer admitted and for a session whose entry is
/// gone, as on any connection, and EMFILE for a link that carries as many
/// channels as it can. The bind of each config fails its folder with the
/// errno, and that folder alone: the link stays up at both ends, the route
/// stays proved, and the folder beside it reads through the link after
/// each. `connection::join`, the attach itself, answers the same before
/// the grant has its word.
#[test]
fn a_hello_refused_for_its_folders_own_reason_leaves_the_link_up() {
    let file = other();
    let macs = Macs::new(QUICK, [LOW, HIGH]);
    let mut cable = Cable::new();
    let first = linking(TRUSTED);
    thread::scope(|scope| {
        let served = cable.queue_pair(SERVER, &HIGH);
        let admit = Admit::As(first.1);
        let port = Port::new(scope, macs.server, &first.0, admit, Some(served));
        let dialer = Dialer::through(&port);
        let made = cable.queue_pair(CLIENT, &LOW);
        let a = Mounted::new(&macs, &dialer, &first.0, || made).unwrap();
        assert_eq!(port.join().len(), 1);
        let (link, served) = (macs.up(CLIENT).unwrap(), macs.up(SERVER).unwrap());
        let mut session_a = a.session(&macs, scope, &first, "entry-own-first", &file);
        let handle = reader(&session_a);
        let read = a.scripted.reading(0, handle, 0, MIB);
        a.scripted.holds(&read, &file);

        let cases = [
            ("revoked", libc::EACCES),
            ("gone", libc::EACCES),
            ("full", libc::EMFILE),
        ];
        for (round, (case, error)) in cases.into_iter().enumerate() {
            let share = linking(TRUSTED);
            let b = Mounted::new(&macs, &dialer, &share.0, found).unwrap();
            assert_eq!((b.link_id, dialer.asked()), (a.link_id, 1), "{case}");
            // The other channels of a full link: the first folder's is one.
            let mut places = Vec::new();
            match case {
                "revoked" => share.0.lock().resolve_mut(share.1).unwrap().authorized = false,
                "gone" => share.0.lock().entries[share.1.index] = None,
                _ => places.extend(
                    (1..crate::cells::lane::CHANNELS)
                        .map(|_| connection::Place::open(Arc::clone(&served)).expect("a channel")),
                ),
            }
            let hello = macs.attaching(&share.0, b.link_id);
            let joined = connection::join(macs.server, &share.0, Role::Primary(share.1), &hello);
            assert_eq!(joined.err(), Some(error), "{case}");
            let name = format!("entry-own-{case}");
            let mut refused = Attached::on(scope, macs.server, share, &name, &file, |_| hello);
            assert_eq!(refused.config(), (error as u32, 0, [0; 16]), "{case}");
            let config = refused.shared.world().replies[0].clone();
            assert_eq!(b.bind(&config), error, "{case}");
            refused.join();
            assert_eq!(b.scripted.state(), (FAILED, error as u32), "{case}");
            assert!(!b.scripted.linked(), "{case}");
            // The link, its route and the folder beside are as they were.
            assert_eq!((link.retired(), served.retired()), (None, None), "{case}");
            let proved = route(&macs, PINNED, DEVICE);
            assert_eq!(proved, Some(macs.key(CLIENT)), "{case}");
            assert_eq!(a.scripted.state(), (ATTACHED, 0), "{case}");
            let read = a.scripted.reading(0, handle, 4096 * (round + 1), MIB);
            a.scripted.holds(&read, &file);
            b.detach();
            drop(places);
            assert_eq!((link.retired(), served.retired()), (None, None), "{case}");
        }
        a.detach();
        ended(&link, &cable, CLIENT);
        session_a.hangup();
        session_a.join();
        ended(&served, &cable, SERVER);
    });
}

/// Folders attach from several threads at once, as their sessions' threads
/// do, and one link hello runs: the host is asked for one channel, one
/// queue pair is created, and every attachment names the one link. Each
/// folder is bound to a channel of its own, and all are detached from
/// several threads at once. Each region then reads detached, the last
/// detach has retired the link and destroyed its queue pair, and no name
/// is left.
#[test]
fn folders_attach_and_detach_from_several_threads_at_once() {
    const FOLDERS: usize = 8;
    let macs = Macs::new(QUICK, [LOW, HIGH]);
    let mut cable = Cable::new();
    let share = linking(TRUSTED);
    thread::scope(|scope| {
        let served = cable.queue_pair(SERVER, &HIGH);
        let admit = Admit::As(share.1);
        let port = Port::new(scope, macs.server, &share.0, admit, Some(served));
        let dialer = Dialer::through(&port);
        let made = Mutex::new(Some(Handed(cable.queue_pair(CLIENT, &LOW))));
        let start = Barrier::new(FOLDERS);
        let (macs, dialer, server) = (&macs, &dialer, &share.0);
        let (made, start) = (&made, &start);
        let folders: Vec<Mounted> = thread::scope(|threads| {
            let attaching: Vec<_> = (0..FOLDERS)
                .map(|_| {
                    threads.spawn(move || {
                        start.wait();
                        let open = || {
                            let made = made.lock().unwrap().take();
                            made.expect("one queue pair for the one link").0
                        };
                        Handed(Mounted::new(macs, dialer, server, open).unwrap())
                    })
                })
                .collect();
            let joined = attaching.into_iter();
            joined.map(|thread| thread.join().unwrap().0).collect()
        });
        assert_eq!(dialer.asked(), 1);
        assert_eq!(port.join().len(), 1);
        assert!(made.lock().unwrap().is_none());
        let link = macs.up(CLIENT).unwrap();
        let served = macs.up(SERVER).unwrap();
        for (index, folder) in folders.iter().enumerate() {
            assert_eq!(&folder.link_id, link.id());
            let channel = macs.first() + 2 * index as u32;
            assert_eq!(folder.bind(&naming(link.id(), channel)), 0);
            assert_eq!(folder.scripted.state(), (ATTACHED, 0));
            assert_eq!(folder.scripted.extension.channel(), channel);
        }
        // RotorFSLinkWake takes any attachment, and none.
        // SAFETY: a live attachment, and no attachment.
        unsafe {
            RotorFSLinkWake(folders[0].folder);
            RotorFSLinkWake(ptr::null());
        }
        assert_eq!(link.retired(), None);

        let start = Barrier::new(FOLDERS);
        let start = &start;
        thread::scope(|threads| {
            for folder in &folders {
                let folder = Handed(folder);
                threads.spawn(move || {
                    let folder = folder;
                    start.wait();
                    folder.0.detach();
                });
            }
        });
        assert_eq!(link.retired(), Some(libc::ENOTCONN));
        ended(&link, &cable, CLIENT);
        assert!(macs.up(CLIENT).is_none());
        assert_eq!(route(macs, PINNED, DEVICE), None);
        for folder in &folders {
            assert_eq!(folder.scripted.state(), (DETACHED, 0));
            assert!(!folder.scripted.linked());
        }
        // No session attached to the server's end.
        served.retire(libc::ECANCELED);
        ended(&served, &cable, SERVER);
    });
}

/// RotorFSLinkAttach refuses a configuration it cannot serve before the
/// host is asked for anything, and leaves its output zeroed whenever it
/// fails. A complete configuration reaches the host's connect, once, with
/// the share's address and port and the pinned fingerprint, and a connect
/// that opens no channel fails the attach with its error: no link is made,
/// no region is created, and the route is not proved. The link's queue pair
/// is created once the server answered the link hello, and when it cannot
/// be created the channel the host opened is cancelled and released, and
/// the server destroys the queue pair it created. RotorFSLinkProved is
/// false for a peer and a device this process has no link on, and writes no
/// GID.
#[test]
fn the_entry_points_refuse_what_they_cannot_serve() {
    let macs = Macs::new(QUICK, [LOW, HIGH]);
    let share = linking(TRUSTED);
    let (name, stop) = (fresh(), AtomicI32::new(0));
    let run = |config: *const link_client::Config| {
        let mut out = link_client::Attached {
            folder: ptr::dangling(),
            region_bytes: 7,
            link_id: [7; 16],
        };
        // SAFETY: a configuration whose pointers live for the call, or
        // null, and a writable output.
        let code = unsafe { RotorFSLinkAttach(config, &mut out) };
        if code != 0 {
            assert!(out.folder.is_null());
            assert_eq!((out.region_bytes, out.link_id), (0, [0; 16]));
        }
        code
    };
    let unasked = Dialer::refusing(libc::EHOSTUNREACH);
    let complete = asking(&macs, &share.0, &name, &unasked, &stop);
    assert_eq!(run(ptr::null()), libc::EINVAL);
    // SAFETY: a complete configuration and no output.
    let unwritten = unsafe { RotorFSLinkAttach(&complete, ptr::null_mut()) };
    assert_eq!(unwritten, libc::EINVAL);
    let partial = ChannelTable {
        peer_fingerprint: None,
        ..ChannelTable {
            read: TLS.read,
            write: TLS.write,
            finish: TLS.finish,
            wait_readable: TLS.wait_readable,
            peer_closed: TLS.peer_closed,
            cancel: TLS.cancel,
            retain: TLS.retain,
            release: TLS.release,
            link_class: TLS.link_class,
            peer_fingerprint: TLS.peer_fingerprint,
            peer_certificate: TLS.peer_certificate,
            arrival_interface: TLS.arrival_interface,
        }
    };
    let long = CString::new(vec![b'n'; region::TLRegionNameBytes as usize + 1]).unwrap();
    type Change<'a> = Box<dyn Fn(&mut link_client::Config) + 'a>;
    let changes: Vec<(c_int, Change<'_>)> = vec![
        (libc::EINVAL, Box::new(|c| c.address = ptr::null())),
        (libc::EINVAL, Box::new(|c| c.port = 0)),
        (libc::EINVAL, Box::new(|c| c.device = ptr::null())),
        (libc::EINVAL, Box::new(|c| c.peer_fingerprint = ptr::null())),
        (
            libc::EINVAL,
            Box::new(|c| c.peer_fingerprint = c"0123456789abcdef".as_ptr()),
        ),
        (
            libc::EINVAL,
            Box::new(|c| {
                c.peer_fingerprint =
                    c"g123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef".as_ptr();
            }),
        ),
        (libc::EINVAL, Box::new(|c| c.local_gid = [0; 16])),
        (libc::EINVAL, Box::new(|c| c.remote_gid = [0xff; 16])),
        (libc::EINVAL, Box::new(|c| c.trust = [0; 16])),
        (libc::EINVAL, Box::new(|c| c.share = [0; 16])),
        (libc::EINVAL, Box::new(|c| c.region_name = ptr::null())),
        (libc::EINVAL, Box::new(|c| c.region_name = c"".as_ptr())),
        (
            libc::ENAMETOOLONG,
            Box::new(|c| c.region_name = long.as_ptr()),
        ),
        (libc::EINVAL, Box::new(|c| c.channel_io = ptr::null())),
        (libc::EINVAL, Box::new(|c| c.channel_io = &partial)),
        (libc::EINVAL, Box::new(|c| c.connect = None)),
    ];
    for (index, (error, change)) in changes.iter().enumerate() {
        let mut config = asking(&macs, &share.0, &name, &unasked, &stop);
        change(&mut config);
        assert_eq!(run(&config), *error, "{index}");
    }
    assert_eq!(unasked.asked(), 0);

    // The process's own registry and device from here: the host is asked,
    // and opens no channel. Its clock stands still, as an attach's does.
    let clock = clock_hooks::arm(|| 500., None);
    assert_eq!(run(&complete), libc::EHOSTUNREACH);
    assert_eq!(unasked.asked(), 1);
    let silent = Dialer::refusing(0);
    let config = asking(&macs, &share.0, &name, &silent, &stop);
    assert_eq!(run(&config), libc::EIO);
    assert_eq!(silent.asked(), 1);
    // A channel to the pinned peer, whose server answers the link hello,
    // and no device for the link's queue pair: the made-up librdma lists
    // none on this thread. CREATION keeps the endpoint tests' parked owner
    // out of this creation's reap.
    let mut cable = Cable::new();
    thread::scope(|scope| {
        let _creation = endpoint::tests::CREATION
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let served = cable.queue_pair(SERVER, &HIGH);
        let admit = Admit::As(share.1);
        let port = Port::new(scope, macs.server, &share.0, admit, Some(served));
        let dialer = Dialer::through(&port);
        let config = asking(&macs, &share.0, &name, &dialer, &stop);
        // The device list could not be read (endpoint_tests.rs).
        assert_eq!(run(&config), libc::EIO);
        assert_eq!(dialer.asked(), 1);
        // The server answered its config and its peer record, and the
        // channel was cancelled and released with no record of the
        // client's on it: the server's queue pair is destroyed.
        let connections = port.join();
        let [(replies, finishes)] = connections.as_slice() else {
            panic!("one link hello");
        };
        assert_eq!((replies.len(), *finishes), (2, 0));
        assert_eq!(status(&replies[0]).0, 0);
    });
    cable.gone(SERVER);
    assert_eq!(cable.destroyed(CLIENT), 0);
    drop(clock);
    assert_eq!(
        Region::open(&name, region::TLRegionBytes as usize).err(),
        Some(libc::ENOENT)
    );
    assert!(macs.up(CLIENT).is_none() && macs.up(SERVER).is_none());
    assert!(macs.client.empty() && macs.server.empty());

    let mut gids = [[7u8; 16]; 2];
    let [local, remote] = &mut gids;
    let mut proved = |fingerprint: *const c_char, device: *const c_char| {
        // SAFETY: terminated strings or null, and 16 writable bytes each.
        unsafe { RotorFSLinkProved(fingerprint, device, local.as_mut_ptr(), remote.as_mut_ptr()) }
    };
    assert!(!proved(PINNED_TEXT.as_ptr(), DEVICE.as_ptr()));
    assert!(!proved(ptr::null(), DEVICE.as_ptr()));
    assert!(!proved(PINNED_TEXT.as_ptr(), ptr::null()));
    assert_eq!(gids, [[7; 16]; 2]);
}

/// An attach's deadline is its host's (`RotorFSLinkConfig.deadline`), a time
/// of the raw monotonic clock: every wait of the attach ends by it. One
/// whose deadline has passed opens no channel, one with less than a
/// connect's two seconds left gives its connect what is left, and one that
/// waits for the link of a hello of the peer waits no longer than its
/// deadline. Each fails with ETIMEDOUT, or the connect's own error, and
/// leaves no region and no call behind.
#[test]
fn an_attach_ends_its_waits_at_its_hosts_deadline() {
    static CLOCK: AtomicU64 = AtomicU64::new(500_000);
    /// The reads of CLOCK, which only the waiting attach's thread reads.
    static READS: AtomicUsize = AtomicUsize::new(0);
    /// The read is counted first, so a read counted after the test moved
    /// the clock sees the time it moved it to.
    fn clock() -> f64 {
        READS.fetch_add(1, Ordering::SeqCst);
        CLOCK.load(Ordering::SeqCst) as f64 / 1000.
    }
    let macs = Macs::new(QUICK, [LOW, HIGH]);
    let share = linking(TRUSTED);
    let (name, stop) = (fresh(), AtomicI32::new(0));
    // The attach's clock stands at 500 s (`attach`).
    let unasked = Dialer::refusing(libc::EHOSTUNREACH);
    let mut late = asking(&macs, &share.0, &name, &unasked, &stop);
    late.deadline = 499.;
    assert_eq!(attach(&macs, &late, found).err(), Some(libc::ETIMEDOUT));
    assert_eq!(unasked.asked(), 0);
    let hurried = Dialer {
        timeout: 750,
        ..Dialer::refusing(libc::EHOSTUNREACH)
    };
    let mut soon = asking(&macs, &share.0, &name, &hurried, &stop);
    soon.deadline = 500.75;
    assert_eq!(attach(&macs, &soon, found).err(), Some(libc::EHOSTUNREACH));
    assert_eq!(hurried.asked(), 1);

    // A share of this Mac answers a link hello of the peer, which makes no
    // link: the attach waits for it, on a clock the test moves.
    let key = macs.key(CLIENT);
    let answering = macs.client.answer(key).unwrap();
    thread::scope(|scope| {
        let waits = scope.spawn(|| {
            let _clock = clock_hooks::arm(clock, None);
            let mut config = asking(&macs, &share.0, &name, &unasked, &stop);
            config.deadline = 508.;
            // SAFETY: a complete configuration whose pointers live for the
            // call.
            unsafe { link_client::attach(macs.client, &config, |_, _| found()) }.err()
        });
        until("the attach to wait", || {
            macs.client.calling(&key) == Some(true)
        });
        // The attach looks at 507.999 s and waits on. Its wait reads the
        // clock once as it begins, for its deadline, and once a look, and an
        // attach that ends reads it once more as it ends, and then no more:
        // four reads show that the first look at the new time went on
        // waiting, even when the first of them was the wait's own start.
        CLOCK.store(507_999, Ordering::SeqCst);
        let from = READS.load(Ordering::SeqCst);
        until("the attach's looks at the clock", || {
            READS.load(Ordering::SeqCst) >= from + 4 || waits.is_finished()
        });
        assert!(!waits.is_finished(), "the attach ended before its deadline");
        CLOCK.store(508_000, Ordering::SeqCst);
        until("the attach's end", || waits.is_finished());
        assert_eq!(waits.join().unwrap(), Some(libc::ETIMEDOUT));
    });
    assert_eq!(unasked.asked(), 0);
    drop(answering);
    assert!(macs.client.empty());
    assert_eq!(
        Region::open(&name, region::TLRegionBytes as usize).err(),
        Some(libc::ENOENT)
    );
}

/// A relay's remote over a channel of a share's port (`Port::connect`), as
/// the Agent's TLS connection to that port is: what the relay uploads is
/// what the port's connection reads, and the relay's cancel and release are
/// the channel's.
unsafe extern "C" fn relay_write(
    channel: *mut c_void,
    bytes: *const c_void,
    length: usize,
) -> bool {
    // SAFETY: the relay's retained channel, and the bytes it lends.
    unsafe { tls_give(channel, bytes.cast(), length, 0) == 0 }
}
unsafe extern "C" fn relay_read(
    channel: *mut c_void,
    destination: *mut c_void,
    consume: relay::Consume,
) -> c_int {
    let mut bytes = [0_u8; 4096];
    loop {
        // SAFETY: the relay's retained channel and the buffer above. A
        // channel with nothing to read naps, and one its relay cancelled
        // answers an error.
        match unsafe { tls_take(channel, bytes.as_mut_ptr(), bytes.len(), 0) } {
            0 => {}
            // SAFETY: the relay's synchronous callback for `destination`.
            read if read > 0 => unsafe {
                return if consume(destination, bytes.as_ptr().cast(), read as usize) {
                    1
                } else {
                    -1
                };
            },
            _ => return -1,
        }
    }
}
const RELAY_IO: relay::Io = relay::Io {
    write: relay_write,
    read: relay_read,
    cancel: tls_cancel,
    release: tls_release,
};
/// A relay, for the thread that runs one of its pumps.
struct Pumped(*mut relay::Relay);
// SAFETY: the pumps use the relay at once by contract, and the test
// destroys it only once both have returned.
unsafe impl Send for Pumped {}
/// The relay of one of a folder's connections, as the folder's broker runs
/// it, to a share's port: both pumps on threads of their own, and the
/// extension's end of the relay's socket, which the test holds.
struct Relayed {
    relay: *mut relay::Relay,
    extension: UnixStream,
    pumps: Vec<thread::JoinHandle<()>>,
}
impl Relayed {
    /// A relay to `port`, bound to the attachment `folder` if it is given
    /// one.
    fn new(port: &Port<'_, '_>, folder: Option<*const Attachment>) -> Self {
        let (local, extension) = UnixStream::pair().unwrap();
        let (local, remote) = (local.into_raw_fd(), port.connect().unwrap());
        // SAFETY: the descriptor and the channel are the relay's from here,
        // and the folder's attachment is live.
        let relay = unsafe {
            match folder {
                Some(folder) => relay::RotorFSRelayCreateBound(local, remote, &RELAY_IO, folder),
                None => relay::RotorFSRelayCreate(local, remote, &RELAY_IO),
            }
        };
        assert!(!relay.is_null());
        let pumps = [true, false].map(|upload| {
            let pumped = Pumped(relay);
            thread::spawn(move || {
                let pumped = pumped;
                // SAFETY: the relay outlives its pumps: `ends` joins them
                // before it destroys it.
                unsafe { relay::RotorFSRelayPump(pumped.0, upload) }
            })
        });
        Self {
            relay,
            extension,
            pumps: pumps.into(),
        }
    }
    /// Waits for both pumps, which a relay that stopped itself ends, and
    /// destroys the relay, as its broker does once they returned.
    fn ends(self) {
        until("the relay to stop itself", || {
            self.pumps.iter().all(thread::JoinHandle::is_finished)
        });
        for pump in self.pumps {
            pump.join().unwrap();
        }
        // SAFETY: both pumps have returned; the handle is consumed once.
        unsafe {
            relay::RotorFSRelayCancel(self.relay);
            relay::RotorFSRelayDestroy(self.relay);
        }
    }
}
/// What a port's server read and answered of a relay that stopped itself:
/// nothing, on the one connection the relay opened.
fn unheard(port: &Port<'_, '_>) {
    let connections = port.join();
    let [(replies, finishes)] = connections.as_slice() else {
        panic!("one connection");
    };
    assert_eq!((replies.len(), *finishes), (0, 0));
}

/// One folder's extension cannot end the link its sibling reads through.
/// Its connections to the peer run through the Agent's relays and present
/// the Agent's certificate, so the peer's server would take what it sends
/// for the Agent's word:
///
/// - An attaching hello that names another link is answered with ESTALE,
///   which the Agent takes to mean that the server lost the link, and
///   retires its own end, with every folder on it.
/// - A link hello makes the server retire every link it has to this Mac
///   over the route.
///
/// The folder's relay passes neither, bound or not: it stops with nothing
/// of the hello passed to the server that the server could act on. The
/// link stays up at both Macs, and the folder beside it reads on.
#[test]
fn a_folders_hello_cannot_end_the_link_its_sibling_reads_through() {
    let one = other();
    let macs = Macs::new(QUICK, [LOW, HIGH]);
    let mut cable = Cable::new();
    let (first, second) = (linking(TRUSTED), linking(TRUSTED));
    thread::scope(|scope| {
        let served = cable.queue_pair(SERVER, &HIGH);
        let admit = Admit::As(first.1);
        let port = Port::new(scope, macs.server, &first.0, admit, Some(served));
        let dialer = Dialer::through(&port);
        let made = cable.queue_pair(CLIENT, &LOW);
        let a = Mounted::new(&macs, &dialer, &first.0, || made).unwrap();
        assert_eq!(port.join().len(), 1);
        let link = macs.up(CLIENT).unwrap();
        let served = macs.up(SERVER).expect("the server's end");
        let mut session = a.session(&macs, scope, &first, "relayed-sibling", &one);
        let handle = reader(&session);
        let read = a.scripted.reading(0, handle, 9, MIB + 5);
        a.scripted.holds(&read, &one);
        // The sibling reads through the link, which is up at both Macs.
        let reads_on = |seat: usize| {
            assert_eq!((link.retired(), served.retired()), (None, None));
            assert!(Arc::ptr_eq(&macs.up(CLIENT).unwrap(), &link));
            assert!(Arc::ptr_eq(&macs.up(SERVER).unwrap(), &served));
            assert_eq!(a.scripted.state(), (ATTACHED, 0));
            let read = a.scripted.reading(seat, handle, MIB, MIB + 1);
            a.scripted.holds(&read, &one);
        };

        // The second folder, of another share, has its place on the link.
        let b = Mounted::new(&macs, &dialer, &second.0, found).unwrap();
        assert_eq!(b.link_id, a.link_id);
        let lane = || {
            let admit = Admit::As(second.1);
            Port::new(scope, macs.server, &second.0, admit, None)
        };
        // Its extension names another link in its attaching hello, and
        // then another route. The other link's ID is the link's with one bit
        // of its first byte changed, a byte the model's server draws the
        // same for every ID (`draw`), so no server of the process has it.
        let mut unknown = b.link_id;
        unknown[0] ^= 1;
        let mut other_link = macs.attaching(&second.0, unknown);
        let mut other_route = macs.attaching(&second.0, b.link_id);
        other_route.0[96..112].copy_from_slice(&HIGH);
        other_route.0[112..128].copy_from_slice(&LOW);
        for hello in [&mut other_link, &mut other_route] {
            let port = lane();
            let mut relayed = Relayed::new(&port, Some(b.folder));
            relayed.extension.write_all(&hello.0).unwrap();
            relayed.ends();
            unheard(&port);
            assert_eq!(b.scripted.state(), (PENDING, 0));
            reads_on(1);
        }

        // A link hello, as the Agent sends its own (link_client.rs), which
        // the share's server would take from this certificate: through the
        // folder's bound relay, and through one that is not bound, as a
        // metadata sibling's is.
        let mut link_hello = macs.attaching(&second.0, b.link_id);
        let flags = protocol::TLShareFlagAccessQuery
            | protocol::TLShareFlagRequireRDMA
            | protocol::TLShareFlagLink;
        link_hello.0[8..12].copy_from_slice(&(flags as u32).to_be_bytes());
        link_hello.0[128..144].fill(0);
        assert!(link_hello.linking() && link_hello.valid(&second.0.share));
        for folder in [Some(b.folder), None] {
            let port = lane();
            let mut relayed = Relayed::new(&port, folder);
            relayed.extension.write_all(&link_hello.0).unwrap();
            relayed.ends();
            unheard(&port);
            assert_eq!(b.scripted.state(), (PENDING, 0));
            reads_on(1);
        }

        // The folder's own hello passes such a relay whole
        // (relay_bound_tests.rs), and nothing here has failed its place.
        b.detach();
        assert_eq!(b.scripted.state().0, DETACHED);
        reads_on(1);
        a.detach();
        assert_eq!(link.retired(), Some(libc::ENOTCONN));
        ended(&link, &cable, CLIENT);
        session.hangup();
        session.join();
        assert_eq!(served.retired(), Some(libc::ENOTCONN));
        ended(&served, &cable, SERVER);
    });
}
