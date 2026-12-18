//! How a link's users come and go, on the two Agents of link_both_tests.rs:
//! a folder's place holds its link from the moment it is made, a link that
//! is lost ends every channel on it, of the folders its Mac mounts and of
//! the sessions it serves, and the folders that come back together make one
//! link, with one queue pair.
//!
//! A folder here is attached as the Agent attaches it, through
//! `link_client::attach`, which is RotorFSLinkAttach for a registry and a
//! queue pair of the test's own, bound with RotorFSLinkBind and let go with
//! RotorFSLinkDetach. A link is lost in the two ways the product loses one:
//! the link watch says that the port's peer went, which fences the queue
//! pair, and the queue pair itself fails, with a completion in error.
//!
//! No test depends on how long a thread takes: a step that must come first
//! is held until the test has seen what it waits for, and a test waits for
//! another thread by looking again (`until`).
use super::*;
use crate::{
    link_client::{RotorFSLinkBind, RotorFSLinkDetach},
    link_watch,
};
use std::sync::Barrier;

/// The address and port of a share, as a host's connect is given them, and
/// the RDMA device of the Agent that attaches.
const ADDRESS: &CStr = c"fe80::2%en7";
const SHARE_PORT: u16 = 49152;
const DEVICE: &CStr = c"rdma_en7";
/// The device a watched queue pair is on, for the link watch: a name of
/// this file's own, since the watch is the process's.
const WATCHED: &CStr = c"rdma_life_test0";

/// The host's connect of an Agent's attaches: its context is this.
struct Dialer<'a, 'scope, 'env> {
    /// The share's port its channels reach.
    port: &'a Port<'scope, 'env>,
    asked: AtomicUsize,
}
impl<'a, 'scope, 'env> Dialer<'a, 'scope, 'env> {
    fn through(port: &'a Port<'scope, 'env>) -> Self {
        Self {
            port,
            asked: AtomicUsize::new(0),
        }
    }
    /// How often the host was asked for a channel.
    fn asked(&self) -> usize {
        self.asked.load(Relaxed)
    }
}
/// What RotorFSLinkConfig.connect is given.
unsafe extern "C" fn dial(
    context: *mut c_void,
    address: *const c_char,
    port: u16,
    _: *const c_char,
    _: c_int,
    _: *mut c_int,
) -> *mut c_void {
    // SAFETY: the configuration's context, which its test keeps, and its
    // terminated address.
    let (dialer, address) = unsafe {
        (
            &*context.cast::<Dialer<'_, '_, '_>>(),
            CStr::from_ptr(address),
        )
    };
    dialer.asked.fetch_add(1, Relaxed);
    assert_eq!((address, port), (ADDRESS, SHARE_PORT));
    dialer.port.connect().unwrap()
}
/// `setup`, on the device the link watch is told about.
fn watched(mut setup: endpoint::Setup) -> endpoint::Setup {
    setup.name = WATCHED.as_ptr();
    setup
}

/// One folder an Agent attached through the entry points: its attachment
/// as the host holds it, the ID of its link, and the extension's side,
/// which the test plays (`Folder`, with no attachment of its own).
struct Entered {
    folder: *const Attachment,
    link_id: [u8; 16],
    scripted: Folder,
}
impl Entered {
    /// Attaches a folder of `share`, a share of the other Agent, at
    /// `agent`, and maps its region as its extension does. A link that is
    /// made takes the queue pair `open` hands out.
    fn new(
        pair: &Pair,
        agent: usize,
        dialer: &Dialer<'_, '_, '_>,
        share: &Share,
        open: impl FnOnce() -> endpoint::Setup,
    ) -> Result<Self, c_int> {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let next = NEXT.fetch_add(1, Relaxed);
        let name = CString::new(format!("/rfs-f{}-{next}", std::process::id())).unwrap();
        // A run that was killed leaves its names, and a later process may
        // have its ID: such a name goes before the attach makes the region.
        let _ = region::unlink(&name);
        let fingerprint = CString::new(vec![CERTS[1 - agent]; 64]).unwrap();
        let stop = AtomicI32::new(0);
        let config = link_client::Config {
            address: ADDRESS.as_ptr(),
            port: SHARE_PORT,
            device: DEVICE.as_ptr(),
            peer_fingerprint: fingerprint.as_ptr(),
            local_gid: GIDS[agent],
            remote_gid: GIDS[1 - agent],
            trust: identity().trust,
            share: share.0.share,
            region_name: name.as_ptr(),
            channel_io: &TLS,
            context: ptr::from_ref(dialer).cast_mut().cast(),
            connect: Some(dial),
            stop: &stop,
            deadline: 0.,
        };
        // This thread's raw clock stands still while it attaches, so no
        // step of a link hello reaches its deadline.
        let _clock = clock_hooks::arm(|| 500., None);
        // SAFETY: a complete configuration whose pointers live for the call.
        let attached = unsafe {
            link_client::attach(pair.registry(agent), &config, |device, gid| {
                assert_eq!((device, gid), (DEVICE, &GIDS[agent]));
                let setup = open();
                if setup.error == 0 {
                    pair.yards[agent].created(&setup);
                }
                setup
            })
        }?;
        let extension = Region::open(&name, attached.region_bytes as usize).unwrap();
        assert_eq!(extension.state(), PENDING);
        // SAFETY: the attachment the attach handed out, which is live.
        let link = Arc::clone(unsafe { &*attached.folder }.link());
        assert_eq!(link.id(), &attached.link_id);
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
    /// Runs the connection of the folder's attaching hello to `share`, a
    /// share of the other Agent whose file is `file`, and binds the folder
    /// to the config its server answered: the session, once it is accepted.
    fn session<'scope>(
        &self,
        pair: &Pair,
        agent: usize,
        scope: &'scope thread::Scope<'scope, '_>,
        share: &Share,
        name: &str,
        file: &[u8],
    ) -> Attached<'scope> {
        let server = (Arc::clone(&share.0), share.1);
        let registry = pair.registry(1 - agent);
        let attached = Attached::on(scope, registry, server, name, file, |server| {
            pair.views[agent].attaching(server, self.link_id)
        });
        let (status, channel, link) = attached.config();
        assert_eq!((status, link), (0, self.link_id));
        let config = attached.shared.world().replies[0].clone();
        assert_eq!(self.bind(&config), 0);
        assert_eq!(self.scripted.state(), (ATTACHED, 0));
        assert_eq!(self.scripted.extension.channel(), channel);
        attached.accepted();
        attached
    }
    /// Reads a megabyte and more of `file` through the folder, in
    /// `session`.
    fn reads(&self, session: &Attached<'_>, file: &[u8]) {
        let read = self.scripted.reading(0, reader(session), 4097, MIB + 9);
        self.scripted.holds(&read, file);
    }
    /// RotorFSLinkDetach, once.
    fn detach(&self) {
        // SAFETY: the reference the attach handed out, given back once.
        unsafe { RotorFSLinkDetach(self.folder) };
    }
}

/// A folder's place holds its link from the moment it is made. The folder
/// whose channel is the last one open on the link goes while another
/// folder's place is made and not yet bound: the link stays up, is still
/// the one its registry returns, and the second folder binds to it and
/// reads. A place that is let go unbound gives its hold back, and the link
/// retires then if nothing else is on it: here once the second folder has
/// gone too and a third, which was never bound, follows it.
///
/// The other Mac's end knows nothing of a place that is not bound. It
/// stays here because the first folder's session is still open on it while
/// the second attaches.
#[test]
fn a_place_that_is_not_bound_yet_holds_its_link() {
    let file = other();
    let pair = Pair::new(PATIENT);
    let mut cable = Cable::new();
    let shares = [Pair::share(B), Pair::share(B)];
    thread::scope(|scope| {
        let (link, far) = pair.link(scope, &mut cable, A, &shares[0]);
        let (first, mut session) = pair.mount(scope, A, &link, &shares[0], "hold-first", &file);
        let read = first.reading(0, reader(&session), 9, MIB);
        first.holds(&read, &file);

        // The second folder's place, and the first folder's end.
        let second = Folder::new(&link);
        drop(first);
        assert_eq!(link.retired(), None);
        assert!(Arc::ptr_eq(&pair.up(A).unwrap(), &link));
        assert_eq!(pair.yards[A].alive(), 1);
        assert_eq!(second.state(), (PENDING, 0));
        let mut second_session =
            pair.views[A].attach(scope, &shares[1], &second, "hold-second", &file);
        let read = second.reading(0, reader(&second_session), 4097, MIB + 9);
        second.holds(&read, &file);
        session.hangup();
        session.join();
        assert_eq!((link.retired(), far.retired()), (None, None));

        // A third place, which is never bound: the link outlives the
        // second folder for it, and goes with it.
        let third = Folder::new(&link);
        drop(second);
        assert_eq!(link.retired(), None);
        assert!(Arc::ptr_eq(&pair.up(A).unwrap(), &link));
        let name = third.name.clone();
        drop(third);
        assert_eq!(link.retired(), Some(libc::ENOTCONN));
        assert!(pair.up(A).is_none());
        ended(&link, &cable, A);
        // The link holds nothing more, and no place is made on it.
        assert_eq!(link.hold(), Err(libc::ENOTCONN));
        let refused = Attachment::create(Arc::clone(&link), &name);
        assert_eq!(refused.err(), Some(libc::ENOTCONN));
        assert_eq!(
            Region::open(&name, region::TLRegionBytes as usize).err(),
            Some(libc::ENOENT)
        );
        second_session.hangup();
        second_session.join();
        assert_eq!(far.retired(), Some(libc::ENOTCONN));
        ended(&far, &cable, B);
    });
    assert!(pair.empty());
}

/// An attach whose link went before it could hold it ensures the link
/// again, and makes the next one itself. The attach waits here for another
/// call that makes the link, and that call's link has retired by the time
/// the attach is given it. The attach then makes a link of its own, with
/// one link hello and one queue pair, and its folder's place is on that
/// one. Its links never stall (QUICK): the new link, which no channel was
/// ever attached to, stays up for as long as the test takes to look.
#[test]
fn an_attach_whose_link_went_first_makes_the_next() {
    let pair = Pair::new(QUICK);
    let (mut lost, mut cable) = (Cable::new(), Cable::new());
    let share = Pair::share(B);
    let (registry, key) = (pair.registry(A), pair.key(A));
    thread::scope(|scope| {
        let served = cable.queue_pair(B, &HIGH);
        let port = pair.port(scope, B, &share, Some(served), None);
        let dialer = Dialer::through(&port);
        let first = Handed(lost.queue_pair(A, &LOW));
        let made = Handed(cable.queue_pair(A, &LOW));
        let (pair, dialer, share) = (&pair, &dialer, &share);
        let (gone, entered) = thread::scope(|calls| {
            // The call that makes the first link: once the attach waits
            // for it, it adopts the link, and retires it before it returns.
            let making = calls.spawn(move || {
                let first = first;
                let limit = links::Limit {
                    stop: &AtomicI32::new(0),
                    deadline: f64::INFINITY,
                };
                registry.ensure(key, &limit, |attempt| {
                    until("the attach to wait", || registry.waiting(&key) == 1);
                    let fence = Arc::new(Fence::new());
                    let link = attempt.adopt(DEVICE, [0x17; 16], first.0, fence, None)?;
                    link.retire(libc::EIO);
                    Ok(Some(link))
                })
            });
            until("the first call", || registry.calling(&key) == Some(false));
            let attaching = calls.spawn(move || {
                let made = made;
                Handed(Entered::new(pair, A, dialer, share, || made.0))
            });
            let gone = making.join().unwrap().unwrap();
            (gone, attaching.join().unwrap().0.unwrap())
        });
        assert_eq!(gone.retired(), Some(libc::EIO));
        ended(&gone, &lost, A);
        assert_eq!(dialer.asked(), 1);
        assert_eq!(port.join().len(), 1);
        let link = pair.up(A).expect("the link the attach made");
        assert_eq!(link.id(), &entered.link_id);
        assert!(!Arc::ptr_eq(&link, &gone));
        assert_eq!(pair.yards[A].counts(), (1, 1));
        assert_eq!(entered.scripted.state(), (PENDING, 0));
        // The place holds the link it is on, and gives it back unbound:
        // nothing was ever attached to the link, which is as new.
        entered.detach();
        assert_eq!(entered.scripted.state(), (DETACHED, 0));
        assert_eq!(link.retired(), None);
        link.retire(libc::ECANCELED);
        ended(&link, &cable, A);
        let far = pair.up(B).expect("the other end");
        far.retire(libc::ECANCELED);
        ended(&far, &cable, B);
    });
    assert!(pair.empty());
}

/// A port that goes down takes its link with everything on it. Four
/// folders that Mac A mounts from B, a folder B mounts from A, and a place
/// of A's that is made and not bound are on one link when A's link watch
/// reports the port's peer gone:
///
/// - A's end retires, once, and is out of A's registry, with the route no
///   longer proved.
/// - Every channel on it ends with the loss: each folder's region reads
///   lost, with the link's error, and the session A served ends as one
///   whose lane failed. The place that was not bound binds no more.
/// - The queue pair stays until every folder that was on it has let go.
///
/// The four folders then come back at one moment, as their sessions'
/// resumes do: each lets its old place go and attaches again. One link
/// hello runs, on one channel, and one queue pair is created: every folder
/// is on the one new link, which the other Mac's end follows by retiring
/// its own old end. Each folder reads again. The folders then go one by
/// one, and the link retires with the last.
#[test]
fn a_port_that_goes_down_ends_every_channel_and_its_folders_return_on_one_link() {
    const FOLDERS: usize = 4;
    let files = [other(), file()];
    let pair = Pair::new(PATIENT);
    let (mut old, mut new) = (Cable::new(), Cable::new());
    let before: Vec<Share> = (0..FOLDERS).map(|_| Pair::share(B)).collect();
    let after: Vec<Share> = (0..FOLDERS).map(|_| Pair::share(B)).collect();
    let back = Pair::share(A);
    thread::scope(|scope| {
        let served = old.queue_pair(B, &HIGH);
        let port = pair.port(scope, B, &before[0], Some(served), None);
        let dialer = Dialer::through(&port);
        let mut made = Some(watched(old.queue_pair(A, &LOW)));
        let folders: Vec<Entered> = before
            .iter()
            .map(|share| {
                let open = || made.take().expect("one queue pair for the one link");
                Entered::new(&pair, A, &dialer, share, open).unwrap()
            })
            .collect();
        assert_eq!(dialer.asked(), 1);
        assert_eq!(port.join().len(), 1);
        let (a, b) = (pair.up(A).unwrap(), pair.up(B).unwrap());
        assert_eq!(pair.yards[A].counts(), (1, 1));
        let mut sessions: Vec<Attached<'_>> = folders
            .iter()
            .zip(&before)
            .enumerate()
            .map(|(index, (folder, share))| {
                let name = format!("life-before-{index}");
                folder.session(&pair, A, scope, share, &name, &files[B])
            })
            .collect();
        let (returned, mut serving) = pair.mount(scope, B, &b, &back, "life-back", &files[A]);
        let pending = Folder::new(&a);
        for (folder, session) in folders.iter().zip(&sessions) {
            folder.reads(session, &files[B]);
        }
        let read = returned.reading(0, reader(&serving), 9, MIB);
        returned.holds(&read, &files[A]);

        // The port's peer goes, as A's link watch sees it.
        assert_eq!(link_watch::lost(WATCHED.to_bytes()), 1);
        until("A's end to retire", || a.retired().is_some());
        assert_eq!(a.retired(), Some(libc::ENOTCONN));
        assert!(pair.up(A).is_none());
        let peer = [CERTS[B]; 64];
        assert_eq!(link_client::route(pair.registry(A), &peer, DEVICE), None);
        for folder in &folders {
            assert_eq!(folder.scripted.state(), (LOST, libc::ENOTCONN as u32));
        }
        // No test closed its TLS channel: its lane's end ended it.
        serving.join();
        let config = naming(a.id(), 10);
        let place = pending.attachment.as_ref().unwrap();
        assert_eq!(place.bind(&config, false).map(drop), Err(libc::ENOTCONN));
        assert_eq!(pending.state(), (FAILED, libc::ENOTCONN as u32));
        assert_eq!(a.hold(), Err(libc::ENOTCONN));
        // One queue pair, which the folders that were on it still keep.
        assert_eq!(pair.yards[A].counts(), (1, 1));
        assert_eq!(pair.yards[A].alive(), 1);
        // Nothing failed at B, whose port is another.
        assert_eq!(b.retired(), None);
        assert_eq!(returned.state(), (ATTACHED, 0));

        // The folders come back together.
        let served = new.queue_pair(B, &HIGH);
        let port = pair.port(scope, B, &after[0], Some(served), None);
        let dialer = Dialer::through(&port);
        let made = Mutex::new(Some(Handed(new.queue_pair(A, &LOW))));
        let start = Barrier::new(FOLDERS);
        let (pair, dialer, made, start) = (&pair, &dialer, &made, &start);
        let again: Vec<Entered> = thread::scope(|threads| {
            let resuming: Vec<_> = folders
                .iter()
                .zip(&after)
                .map(|(lost, share)| {
                    let lost = Handed(lost);
                    threads.spawn(move || {
                        let lost = lost;
                        start.wait();
                        lost.0.detach();
                        let open = || {
                            let made = made.lock().unwrap().take();
                            made.expect("one queue pair for the one link").0
                        };
                        Handed(Entered::new(pair, A, dialer, share, open).unwrap())
                    })
                })
                .collect();
            let joined = resuming.into_iter();
            joined.map(|thread| thread.join().unwrap().0).collect()
        });
        assert_eq!(dialer.asked(), 1);
        assert_eq!(port.join().len(), 1);
        assert!(made.lock().unwrap().is_none());
        assert_eq!(pair.yards[A].counts().0, 2);
        // Every folder that was on the old link has let go.
        ended(&a, &old, A);
        assert_eq!(pair.yards[A].alive(), 1);
        let link = pair.up(A).expect("the one new link");
        assert_ne!(link.id(), a.id());
        for folder in &again {
            assert_eq!(&folder.link_id, link.id());
            assert!(Arc::ptr_eq(&folder.scripted.link, &link));
        }
        // The link hello told B that A lost its end: B's own old end
        // retires, with the folder B mounted and the sessions it served.
        assert_eq!(b.retired(), Some(libc::ESTALE));
        assert_eq!(returned.state(), (LOST, libc::ESTALE as u32));
        for session in &mut sessions {
            session.join();
        }
        drop(returned);
        ended(&b, &old, B);
        let far = pair.up(B).expect("B's end of the new link");
        assert_eq!(far.id(), link.id());

        let mut resumed: Vec<Attached<'_>> = again
            .iter()
            .zip(&after)
            .enumerate()
            .map(|(index, (folder, share))| {
                let name = format!("life-after-{index}");
                folder.session(pair, A, scope, share, &name, &files[B])
            })
            .collect();
        let channels: Vec<u32> = again
            .iter()
            .map(|folder| folder.scripted.extension.channel())
            .collect();
        assert_eq!(channels, [2, 4, 6, 8]);
        for (folder, session) in again.iter().zip(&resumed) {
            folder.reads(session, &files[B]);
        }
        assert_eq!((link.retired(), far.retired()), (None, None));

        // The folders go one by one, and the link with the last.
        for (index, folder) in again.iter().enumerate() {
            assert_eq!(link.retired(), None);
            folder.detach();
            assert_eq!(folder.scripted.state(), (DETACHED, 0));
            assert_eq!(link.retired().is_some(), index == FOLDERS - 1);
        }
        assert_eq!(link.retired(), Some(libc::ENOTCONN));
        ended(&link, &new, A);
        assert_eq!(pair.yards[A].alive(), 0);
        for session in &mut resumed {
            session.hangup();
            session.join();
        }
        assert_eq!(far.retired(), Some(libc::ENOTCONN));
        ended(&far, &new, B);
        drop(pending);
    });
    assert!(pair.empty());
}

/// A queue pair that fails takes its link with everything on it, as a port
/// that goes down does. A cell that is longer than the receive it lands in
/// fails the queue pair it lands at, Mac A's here: its completions come
/// back in error, A's end retires with EPROTO, as on any completion in
/// error, the folder A mounts reads lost with it, and the session A serves
/// ends as one whose lane failed. The queue pair is destroyed once the folder lets go.
/// Nothing fails at the other end, which goes with its own channels. Its
/// links never stall (QUICK): the request the other end's folder sent,
/// which no cell answers, stays open for as long as the test takes to look.
#[test]
fn a_queue_pair_that_fails_ends_the_channels_of_both_kinds() {
    let files = [other(), file()];
    let pair = Pair::new(QUICK);
    let mut cable = Cable::new();
    let shares = [Pair::share(A), Pair::share(B)];
    thread::scope(|scope| {
        let (a, b) = pair.link(scope, &mut cable, A, &shares[B]);
        let (from_b, mut session_b) =
            pair.mount(scope, A, &a, &shares[B], "broken-first", &files[B]);
        let (from_a, mut session_a) =
            pair.mount(scope, B, &b, &shares[A], "broken-second", &files[A]);
        let handle_a = reader(&session_a);
        let read = from_b.reading(0, reader(&session_b), 0, MIB);
        from_b.holds(&read, &files[B]);
        let read = from_a.reading(0, handle_a, 0, MIB);
        from_a.holds(&read, &files[A]);

        // The next cell B sends is too long for its receive at A: the
        // REQUEST of the folder B mounts.
        let armed = Arc::new(AtomicBool::new(true));
        let once = Arc::clone(&armed);
        cable.wire.tap(move |end, bytes| {
            if end == B && once.swap(false, Relaxed) {
                bytes.push(0);
            }
            Fate::Deliver
        });
        let asked = from_a.reading(0, handle_a, 4096, MIB);
        until("A's end to retire", || a.retired().is_some());
        assert!(!armed.load(Relaxed));
        assert_eq!(a.retired(), Some(libc::EPROTO));
        assert!(pair.up(A).is_none());
        assert_eq!(from_b.state(), (LOST, libc::EPROTO as u32));
        // No test closed its TLS channel: its lane's end ended it.
        session_a.join();
        assert_eq!(pair.yards[A].alive(), 1);
        drop(from_b);
        ended(&a, &cable, A);
        assert_eq!(pair.yards[A].alive(), 0);

        // B's end: nothing failed there, and its folder's request has no
        // answer. It goes with its channels.
        assert_eq!(b.retired(), None);
        assert_eq!(from_a.state(), (ATTACHED, 0));
        assert_eq!(from_a.done(asked.seat, asked.id), None);
        session_b.hangup();
        session_b.join();
        assert_eq!(b.retired(), None);
        drop(from_a);
        assert_eq!(b.retired(), Some(libc::ENOTCONN));
        ended(&b, &cable, B);
    });
    assert!(pair.empty());
}

/// A folder that is let go while a read of it is under way is confirmed
/// by the link's thread before its host's call returns, and nothing is
/// handed over under its region's slots after that. The first cells of the read have
/// landed and the rest are on the wire when the host detaches the folder:
/// when the detach returns the region reads detached, which the link's
/// thread wrote as it dropped the channel, and the Agent's own mapping has
/// gone with the attachment. The cells that were on their way then land for
/// no channel and are dropped: no cell is handed over for the read's later
/// cells, the count of the cells a reader may take stays where it was, and
/// the request never reads done.
/// The link stays up, and the other folder on it, whose cells are behind
/// those on the wire, reads on. Its links never stall (QUICK): the cells
/// the wire holds stay in flight for as long as the test takes to look.
#[test]
fn a_folder_let_go_mid_read_is_confirmed_before_its_region_goes() {
    const BEFORE: usize = 20;
    let file = file();
    let pair = Pair::new(QUICK);
    let mut cable = Cable::new();
    let shares = [Pair::share(B), Pair::share(B)];
    thread::scope(|scope| {
        let served = cable.queue_pair(B, &HIGH);
        let port = pair.port(scope, B, &shares[0], Some(served), None);
        let dialer = Dialer::through(&port);
        let mut made = Some(cable.queue_pair(A, &LOW));
        let folders: Vec<Entered> = shares
            .iter()
            .map(|share| {
                let open = || made.take().expect("one queue pair for the one link");
                Entered::new(&pair, A, &dialer, share, open).unwrap()
            })
            .collect();
        assert_eq!(port.join().len(), 1);
        let (link, far) = (pair.up(A).unwrap(), pair.up(B).unwrap());
        let mut sessions: Vec<Attached<'_>> = folders
            .iter()
            .zip(&shares)
            .enumerate()
            .map(|(index, (folder, share))| {
                let name = format!("life-mid-{index}");
                folder.session(&pair, A, scope, share, &name, &file)
            })
            .collect();
        let (going, staying) = (&folders[0], &folders[1]);
        staying.reads(&sessions[1], &file);

        // The first cells B sends land, and the wire holds the rest.
        let sent = Arc::new(AtomicUsize::new(0));
        let count = Arc::clone(&sent);
        cable.wire.tap(move |end, _| {
            if end == B && count.fetch_add(1, Relaxed) >= BEFORE {
                Fate::Hold
            } else {
                Fate::Deliver
            }
        });
        let asked = going.scripted.reading(0, reader(&sessions[0]), 0, 8 * MIB);
        // The Agent hands each cell over under its slot as it lands, and
        // counts the cells a reader may take once their group is whole.
        let written = |sequence: usize| {
            let slot = asked.slots[sequence];
            going.scripted.extension.handed(slot).is_some()
        };
        let ready = || going.scripted.extension.get(asked.seat, Word::Ready);
        until("the read's first cells", || written(BEFORE - 1));
        until("cells on the wire", || sent.load(Relaxed) > BEFORE);
        let counted = ready();
        going.detach();
        assert_eq!(going.scripted.state(), (DETACHED, 0));
        assert_eq!(link.retired(), None);

        // The cells that were on their way land, and the other folder's
        // behind them.
        cable.wire.tap(|_, _| Fate::Deliver);
        cable.wire.release();
        staying.reads(&sessions[1], &file);
        assert_eq!(ready(), counted);
        assert_eq!(going.scripted.done(asked.seat, asked.id), None);
        for sequence in 0..asked.slots.len() {
            assert_eq!(written(sequence), sequence < BEFORE, "cell {sequence}");
        }
        assert_eq!((link.retired(), far.retired()), (None, None));

        sessions[0].hangup();
        sessions[0].join();
        staying.detach();
        assert_eq!(link.retired(), Some(libc::ENOTCONN));
        ended(&link, &cable, A);
        sessions[1].hangup();
        sessions[1].join();
        assert_eq!(far.retired(), Some(libc::ENOTCONN));
        ended(&far, &cable, B);
    });
    assert!(pair.empty());
}

/// A port whose queue pairs are all taken refuses the link's, and the
/// attach fails with ENOMEM, which its host tells from every other error:
/// the folder then runs over a slower connection. The peer's server had
/// answered the link hello and created its end, which it destroys when the
/// hello's channel ends unproved. Nothing is left at either Mac: no link,
/// no queue pair, no call under way. Once the port has a queue pair to
/// give, the next attach makes the link, and its folder reads.
#[test]
fn a_port_whose_queue_pairs_are_taken_refuses_the_link_with_enomem() {
    let file = other();
    let pair = Pair::new(PATIENT);
    let (mut taken, mut cable) = (Cable::new(), Cable::new());
    let share = Pair::share(B);
    thread::scope(|scope| {
        let served = taken.queue_pair(B, &HIGH);
        let port = pair.port(scope, B, &share, Some(served), None);
        let dialer = Dialer::through(&port);
        // What the creation of a lane's endpoint reports when librdma
        // refuses the queue pair with ENOMEM (endpoint.rs, `lane`).
        let refused = || endpoint::Setup {
            error: libc::EIO,
            stage: 5,
            created: crate::resources::Created {
                error: libc::ENOMEM,
                stage: 7,
                ..crate::resources::Created::default()
            },
            ..endpoint::Setup::default()
        };
        let attached = Entered::new(&pair, A, &dialer, &share, refused);
        assert_eq!(attached.err(), Some(libc::ENOMEM));
        assert_eq!(dialer.asked(), 1);
        // The server answered its config and its peer record, and the
        // channel was cancelled and released with no record of the
        // client's on it.
        let connections = port.join();
        let [(replies, finishes)] = connections.as_slice() else {
            panic!("one link hello");
        };
        assert_eq!((replies.len(), *finishes), (2, 0));
        assert_eq!(status(&replies[0]).0, 0);
        taken.gone(B);
        assert_eq!(taken.destroyed(A), 0);
        assert_eq!(pair.yards[A].counts(), (0, 0));
        assert!(pair.up(A).is_none() && pair.up(B).is_none());
        assert!(pair.empty());

        let served = cable.queue_pair(B, &HIGH);
        let port = pair.port(scope, B, &share, Some(served), None);
        let dialer = Dialer::through(&port);
        let made = cable.queue_pair(A, &LOW);
        let folder = Entered::new(&pair, A, &dialer, &share, || made).unwrap();
        assert_eq!(port.join().len(), 1);
        let (link, far) = (pair.up(A).unwrap(), pair.up(B).unwrap());
        assert_eq!(pair.yards[A].counts(), (1, 1));
        let mut session = folder.session(&pair, A, scope, &share, "life-free", &file);
        folder.reads(&session, &file);
        folder.detach();
        assert_eq!(link.retired(), Some(libc::ENOTCONN));
        ended(&link, &cable, A);
        session.hangup();
        session.join();
        assert_eq!(far.retired(), Some(libc::ENOTCONN));
        ended(&far, &cable, B);
    });
    assert!(pair.empty());
}

/// Four folders of one peer, more than a port has queue pairs, read and
/// write at once over one. Each folder, on a thread of its own, reads three
/// megabytes of its share's file as a stream and writes two megabytes and
/// more into it, two folders in that order and two in the other, so reads
/// and writes of different folders cross on the link, then reads back what
/// it wrote: the read's cells hold the file's bytes, the file holds what
/// was written, and the second read returns it. Each Mac created one queue
/// pair, and none failed. The folders then go
/// one by one, and the link with the last.
#[test]
fn four_folders_read_and_write_at_once_over_one_queue_pair() {
    const FOLDERS: usize = 4;
    let file = other();
    let pair = Pair::new(PATIENT);
    let mut cable = Cable::new();
    let shares: Vec<Share> = (0..FOLDERS).map(|_| Pair::share(B)).collect();
    thread::scope(|scope| {
        let served = cable.queue_pair(B, &HIGH);
        let port = pair.port(scope, B, &shares[0], Some(served), None);
        let dialer = Dialer::through(&port);
        let mut made = Some(cable.queue_pair(A, &LOW));
        let folders: Vec<Entered> = shares
            .iter()
            .map(|share| {
                let open = || made.take().expect("one queue pair for the one link");
                Entered::new(&pair, A, &dialer, share, open).unwrap()
            })
            .collect();
        assert_eq!(dialer.asked(), 1);
        assert_eq!(port.join().len(), 1);
        let (link, far) = (pair.up(A).unwrap(), pair.up(B).unwrap());
        let mut sessions: Vec<Attached<'_>> = folders
            .iter()
            .zip(&shares)
            .enumerate()
            .map(|(index, (folder, share))| {
                let name = format!("life-both-{index}");
                folder.session(&pair, A, scope, share, &name, &file)
            })
            .collect();
        let file = &file;
        thread::scope(|threads| {
            for (index, (folder, session)) in folders.iter().zip(&sessions).enumerate() {
                let (folder, handle) = (Handed(folder), writer(session));
                let path = session.path.clone();
                threads.spawn(move || {
                    let folder = folder;
                    let scripted = &folder.0.scripted;
                    let written: Vec<u8> = (0..2 * MIB + 70_001)
                        .map(|at| pattern(at) ^ (0x11 * (index as u8 + 1)))
                        .collect();
                    let offset = MIB + 4097 * (index + 1);
                    // A lane has reads open or a write, not both, so each
                    // folder takes its turns: every other one reads first.
                    let reads = |holding: &[u8]| {
                        let read = scripted.reading(0, handle, 9 + index, 3 * MIB + 5);
                        scripted.holds(&read, holding);
                    };
                    if index % 2 == 0 {
                        reads(file);
                    }
                    let wrote = scripted.write(handle, offset, &written);
                    assert_eq!(wrote, (0, DONE | RESPONDED), "folder {index}");
                    let stored = std::fs::read(&path).unwrap();
                    let end = offset + written.len();
                    assert_eq!(stored.len(), file.len());
                    assert!(stored[offset..end] == written[..]);
                    assert!(stored[..offset] == file[..offset] && stored[end..] == file[end..]);
                    if index % 2 == 1 {
                        reads(&stored);
                    }
                    let back = scripted.reading(1, handle, offset - 5, written.len() + 9);
                    scripted.holds(&back, &stored);
                });
            }
        });
        for agent in [A, B] {
            assert_eq!(pair.yards[agent].counts(), (1, 1), "agent {agent}");
        }
        assert_eq!((link.retired(), far.retired()), (None, None));

        for (index, folder) in folders.iter().enumerate() {
            assert_eq!(link.retired(), None);
            folder.detach();
            assert_eq!(link.retired().is_some(), index == FOLDERS - 1);
        }
        ended(&link, &cable, A);
        for session in &mut sessions {
            session.hangup();
            session.join();
        }
        assert_eq!(far.retired(), Some(libc::ENOTCONN));
        ended(&far, &cable, B);
    });
    assert!(pair.empty());
}
