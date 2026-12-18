//! One link for both directions, end to end: two Macs' Agents, A and B,
//! each with a registry of links of its own, shares of its own, which the
//! other mounts, and folders it mounts from the other, joined by one
//! made-up cable (`Cable`) and made-up TLS channels.
//!
//! Every part is the real one, as in link_hello_tests.rs, at both Agents:
//! `link_client::ensure` settles the link, a link hello's connection runs
//! `connection::serve`, a folder's attaching hello reaches a share's
//! server, the Agent's channel runs the folder's requests over the link,
//! and the server's session serves them from a real file. The test plays
//! each folder's extension on a mapping of the folder's region.
//!
//! Agent A has the lower GID. Each Agent keeps the link under the key of
//! its peer, whichever of them made it: the call that makes a link and the
//! share's server that answers a link hello build the same key at one
//! Agent, and the two Agents' keys mirror each other.
//!
//! The tests that make both Agents ask at one moment script the order of
//! the steps and depend on no thread's speed: a gate holds a hello back at
//! the port it was sent to, as a network would, and a call is held where
//! it opens its channel or creates its queue pair until the test lets it
//! go. Each test counts the queue pairs each Agent created and the most it
//! had alive at once (`Yard`).
use super::*;

/// The two Agents, which are also the ends of a cable: A's GID is the
/// lower.
const A: usize = 0;
const B: usize = 1;
const GIDS: [[u8; 16]; 2] = [LOW, HIGH];
/// The fingerprint of each Agent's certificate is all this digit.
const CERTS: [u8; 2] = *b"ab";

/// The process's clock, which no test's hook stops.
fn real() -> f64 {
    static START: LazyLock<Instant> = LazyLock::new(Instant::now);
    START.elapsed().as_secs_f64()
}
/// How the links of these tests' registries wait, where no test moves the
/// clock: as QUICK's do, but their stall is LIMIT of the process's clock. A
/// call that waits for the link its peer brings gives up then, and a new
/// link that no channel took retires, so a test that fails ends. Either
/// may span several steps of its test, each under `until`'s guard, so the
/// stall is only a guard against a hang, and the longer.
const PATIENT: links::Timing = links::Timing {
    stall: LIMIT.as_secs_f64(),
    clock: real,
    ..QUICK
};

/// A share's server and the entry its peer's certificate is trusted on.
type Share = (Arc<Server>, Reference);

/// The two Agents on one route.
struct Pair {
    /// Each Agent as the Mac that mounts the other's shares: its registry
    /// is the view's client's, and the other's the server's.
    views: [Macs; 2],
    /// The queue pairs each Agent created.
    yards: [Arc<Yard>; 2],
}
impl Pair {
    fn new(timing: links::Timing) -> Self {
        let registries = [registry(timing), registry(timing)];
        let view = |client: usize| Macs {
            client: registries[client],
            server: registries[1 - client],
            gids: [GIDS[client], GIDS[1 - client]],
            pinned: [CERTS[1 - client]; 64],
            trusted: CERTS[client],
        };
        Self {
            views: [view(A), view(B)],
            yards: [Arc::default(), Arc::default()],
        }
    }
    fn registry(&self, agent: usize) -> &'static links::Registry {
        self.views[agent].client
    }
    /// The key `agent` keeps its link to the other under, as its call that
    /// makes a link builds it.
    fn key(&self, agent: usize) -> links::Key {
        self.views[agent].key(CLIENT)
    }
    /// The link `agent` has up to the other.
    fn up(&self, agent: usize) -> Option<Arc<links::Handle>> {
        self.views[agent].up(CLIENT)
    }
    /// A share of `agent`, which trusts the other Agent's certificate.
    fn share(agent: usize) -> Share {
        linking(CERTS[1 - agent])
    }
    /// The port of `share`, a share of `agent`, as the other Agent's host
    /// reaches it for a link hello. A connection that creates a queue pair
    /// takes `setup`, and one whose hello `gate` holds back serves it once
    /// the gate is open.
    fn port<'scope, 'env>(
        &self,
        scope: &'scope thread::Scope<'scope, 'env>,
        agent: usize,
        share: &Share,
        setup: Option<endpoint::Setup>,
        gate: Option<&Arc<AtomicBool>>,
    ) -> Port<'scope, 'env> {
        let registry = self.registry(agent);
        let mut port = Port::new(scope, registry, &share.0, Admit::As(share.1), setup);
        port.presents = [CERTS[agent]; 64];
        port.script = Script {
            yard: Some(Arc::clone(&self.yards[agent])),
            gate: gate.cloned(),
        };
        port
    }
    /// The call of `agent` for its link to the other, for a folder of
    /// `share`, a share of the other: its host opens its channels with
    /// `connect`, and a link it makes takes the queue pair `open` hands
    /// out, its own end of a cable.
    fn ensure_with(
        &self,
        agent: usize,
        connect: &dyn Fn(f64) -> Result<*mut c_void, c_int>,
        share: &Server,
        open: impl FnOnce() -> endpoint::Setup,
    ) -> Result<Arc<links::Handle>, c_int> {
        let view = &self.views[agent];
        // This thread's raw clock stands still while it settles the link,
        // so no step of a hello reaches its deadline.
        let _clock = clock_hooks::arm(|| 500., None);
        let stop = AtomicI32::new(0);
        let peer = Peer {
            fingerprint: &view.pinned,
            device: c"rdma_en7",
            local: GIDS[agent],
            remote: GIDS[1 - agent],
            share: share.share,
            trust: identity().trust,
        };
        let host = Host {
            io: ChannelIo::complete(&TLS).unwrap(),
            stop: &stop,
            deadline: f64::INFINITY,
            connect,
        };
        link_client::ensure(view.client, &peer, &host, |device, gid| {
            assert_eq!((device, gid), (c"rdma_en7", &GIDS[agent]));
            let setup = open();
            self.yards[agent].created(&setup);
            setup
        })
    }
    /// The same, through `port`, a port of the other Agent: a link that is
    /// made takes the queue pair `setup`, and a call that is given none
    /// creates none.
    fn ensure(
        &self,
        agent: usize,
        port: &Port<'_, '_>,
        setup: Option<endpoint::Setup>,
    ) -> Result<Arc<links::Handle>, c_int> {
        self.ensure_with(agent, &|_| port.connect(), &port.server, || {
            setup.expect("a queue pair for the link that is made")
        })
    }
    /// Makes the link over `cable` from `maker`, with a link hello to
    /// `share`, a share of the other Agent: the maker's end and the
    /// other's.
    fn link<'scope>(
        &self,
        scope: &'scope thread::Scope<'scope, '_>,
        cable: &mut Cable,
        maker: usize,
        share: &Share,
    ) -> (Arc<links::Handle>, Arc<links::Handle>) {
        let taker = 1 - maker;
        let served = cable.queue_pair(taker, &GIDS[taker]);
        let port = self.port(scope, taker, share, Some(served), None);
        let made = cable.queue_pair(maker, &GIDS[maker]);
        let link = self.ensure(maker, &port, Some(made)).unwrap();
        assert_eq!(port.join().len(), 1);
        let far = self.up(taker).expect("the other end");
        assert_eq!(
            (link.origin(), far.origin()),
            (Origin::Made, Origin::Answered)
        );
        assert_eq!(link.id(), far.id());
        (link, far)
    }
    /// Mounts a folder of `share`, a share of the other Agent whose file
    /// is `file`, at `agent`, through `link`, which is `agent`'s end: the
    /// folder, and its session at the other Agent.
    fn mount<'scope>(
        &self,
        scope: &'scope thread::Scope<'scope, '_>,
        agent: usize,
        link: &Arc<links::Handle>,
        share: &Share,
        name: &str,
        file: &[u8],
    ) -> (Folder, Attached<'scope>) {
        let folder = Folder::new(link);
        let session = self.views[agent].attach(scope, share, &folder, name, file);
        assert!(!folder.linked());
        (folder, session)
    }
    /// Nothing is up and nothing under way in either registry.
    fn empty(&self) -> bool {
        self.registry(A).empty() && self.registry(B).empty()
    }
}

/// A flag a held step waits for, and one it sets when it is reached.
#[derive(Default)]
struct Hold {
    reached: AtomicBool,
    released: AtomicBool,
}
impl Hold {
    /// The held step: says that it is reached, and waits to be let go. Its
    /// test lets it go after several steps of its own, each under
    /// `until`'s guard, so it waits under LIMIT, a longer one.
    fn wait(&self) {
        self.reached.store(true, Relaxed);
        let deadline = Instant::now() + LIMIT;
        while !self.released.load(Relaxed) {
            assert!(
                Instant::now() < deadline,
                "timed out waiting for the held step's release within {LIMIT:?}"
            );
            thread::sleep(NAP);
        }
    }
    /// Waits until the step is reached.
    fn reached(&self) {
        until("the held step", || self.reached.load(Relaxed));
    }
    fn release(&self) {
        self.released.store(true, Relaxed);
    }
}

/// What one refused link hello's connection wrote: a config whose status
/// is EALREADY, which names no link, and nothing else.
fn refused(connections: &[(Vec<Vec<u8>>, usize)]) {
    let [(replies, finishes)] = connections else {
        panic!("one link hello");
    };
    assert_eq!((replies.len(), *finishes), (1, 1));
    assert_eq!(status(&replies[0]), (libc::EALREADY as u32, 0, [0; 16]));
}
/// A folder each Agent mounts from the other reads through the link whose
/// ends are `links`, both at once, each the file of a share of the other.
/// Then the folders and their sessions go, and the link with its last
/// channel, at each end.
fn reads_both_ways<'scope>(
    scope: &'scope thread::Scope<'scope, '_>,
    pair: &Pair,
    shares: [&Share; 2],
    links: [&Arc<links::Handle>; 2],
    name: &str,
) {
    let files = [other(), file()];
    let mut mounted = Vec::new();
    for agent in [A, B] {
        let name = format!("{name}-{agent}");
        let from = 1 - agent;
        mounted.push(pair.mount(
            scope,
            agent,
            links[agent],
            shares[from],
            &name,
            &files[from],
        ));
    }
    let numbers: Vec<u32> = mounted
        .iter()
        .map(|(folder, _)| folder.extension.channel())
        .collect();
    // Each session's channel has the number its server's end drew.
    assert_eq!(numbers, [2, 1]);
    let reads: Vec<Asked> = mounted
        .iter()
        .map(|(folder, session)| folder.reading(0, reader(session), 4097, MIB + 9))
        .collect();
    for (agent, ((folder, _), read)) in mounted.iter().zip(&reads).enumerate() {
        folder.holds(read, &files[1 - agent]);
    }
    assert_eq!((links[A].retired(), links[B].retired()), (None, None));
    for (folder, mut session) in mounted {
        drop(folder);
        session.hangup();
        session.join();
    }
    for link in links {
        assert_eq!(link.retired(), Some(libc::ENOTCONN));
    }
}
/// The calls of both Agents returned the two ends of one link over
/// `cable`, which A made and B answered, and neither Agent created a
/// second queue pair. The link serves both ways, and when it has gone
/// nothing is left.
fn settled<'scope>(
    scope: &'scope thread::Scope<'scope, '_>,
    pair: &Pair,
    cable: &Cable,
    shares: [&Share; 2],
    links: [&Arc<links::Handle>; 2],
    name: &str,
) {
    assert_eq!(
        (links[A].origin(), links[B].origin()),
        (Origin::Made, Origin::Answered)
    );
    assert_eq!(links[A].id(), links[B].id());
    for agent in [A, B] {
        assert!(Arc::ptr_eq(&pair.up(agent).unwrap(), links[agent]));
        assert_eq!(pair.yards[agent].counts(), (1, 1), "agent {agent}");
        assert_eq!(pair.registry(agent).calling(&pair.key(agent)), None);
    }
    reads_both_ways(scope, pair, shares, links, name);
    for agent in [A, B] {
        ended(links[agent], cable, agent);
        assert_eq!(pair.yards[agent].alive(), 0);
    }
    assert!(pair.empty());
}

/// Each Agent keeps the link under the key of its peer, and builds the
/// same key whether it makes the link or answers the hello that makes it:
/// the peer's fingerprint, its own GID and the peer's. The two Agents'
/// keys are mirror images: each one's local GID is the other's remote.
#[test]
fn the_two_ends_of_a_link_keep_it_under_keys_that_mirror_each_other() {
    let pair = Pair::new(PATIENT);
    let keys = [pair.key(A), pair.key(B)];
    for agent in [A, B] {
        let (own, far) = (&keys[agent], &keys[1 - agent]);
        assert_eq!(own.fingerprint, [CERTS[1 - agent]; 64]);
        assert_eq!((own.local, own.remote), (far.remote, far.local));
        assert_eq!((own.local, own.remote), (GIDS[agent], GIDS[1 - agent]));
        // The key a share of this Agent builds from the other's hello.
        assert_eq!(*own, pair.views[1 - agent].key(SERVER));
    }
    // Whichever Agent makes the link, each end is adopted under its
    // Agent's key: the maker's by its call, and the other's by the share
    // that answered the link hello.
    for maker in [A, B] {
        let mut cable = Cable::new();
        let share = Pair::share(1 - maker);
        thread::scope(|scope| {
            let (made, answered) = pair.link(scope, &mut cable, maker, &share);
            assert_eq!(
                (made.key(), answered.key()),
                (&keys[maker], &keys[1 - maker])
            );
            assert!(Arc::ptr_eq(&pair.up(maker).unwrap(), &made));
            made.retire(libc::ECANCELED);
            ended(&made, &cable, maker);
            answered.retire(libc::ECANCELED);
            ended(&answered, &cable, 1 - maker);
        });
    }
    assert!(pair.empty());
}

/// One link carries the folders each Mac mounts from the other, whichever
/// Mac made it. The maker's folder needs the link first: a link hello to a
/// share of the other Mac makes it, and the folder reads end to end. The
/// other Mac then mounts a folder of the maker's: its call finds the link
/// its share's server adopted, with no channel opened, no hello sent and
/// no second queue pair, the folder's session attaches to the link the
/// maker made, and the folder reads end to end over the same queue pair.
/// The two sessions' channels have numbers of the two parities, each drawn
/// by the end that serves it.
///
/// Both directions then stream at once: a stream read each way and a
/// write one way, by a second folder the maker mounts, then batches one
/// way while the other way reads back what was written. Every byte is the
/// right one.
///
/// The link stays at each end while a channel of either kind is attached
/// there, and the last one's detach retires it. The next call then makes a
/// link again, here from the other Mac. No slot, name or thread is left.
#[test]
fn one_link_carries_the_folders_each_mac_mounts_from_the_other() {
    for maker in [A, B] {
        let taker = 1 - maker;
        // The file of each Agent's shares: the taker's is the long one.
        let mut files = [other(), file()];
        files.swap(A, maker);
        let pair = Pair::new(PATIENT);
        let (mut cable, mut next) = (Cable::new(), Cable::new());
        let shares = [Pair::share(A), Pair::share(B)];
        // A second share of the taker's, which the maker writes.
        let written_share = Pair::share(taker);
        let name = |part: &str| format!("both-{maker}-{part}");
        thread::scope(|scope| {
            let (link, far) = pair.link(scope, &mut cable, maker, &shares[taker]);
            let (mounted, mut session) = pair.mount(
                scope,
                maker,
                &link,
                &shares[taker],
                &name("first"),
                &files[taker],
            );
            let handle = reader(&session);
            let read = mounted.reading(0, handle, 5, 2 * MIB + 17);
            mounted.holds(&read, &files[taker]);

            // The other Mac mounts a folder of the maker's: the link is up.
            let back = pair.port(scope, maker, &shares[maker], None, None);
            let same = pair.ensure(taker, &back, None).unwrap();
            assert!(Arc::ptr_eq(&same, &far));
            assert_eq!(back.connects(), 0);
            assert_eq!(back.join().len(), 0);
            for agent in [A, B] {
                assert_eq!(pair.yards[agent].counts(), (1, 1));
            }
            let (returned, mut session_back) = pair.mount(
                scope,
                taker,
                &far,
                &shares[maker],
                &name("second"),
                &files[maker],
            );
            assert_eq!(session_back.config().2, *link.id());
            // Each channel's number is its server's end's first.
            assert_eq!(
                (mounted.extension.channel(), returned.extension.channel()),
                (
                    links::first_channel(&GIDS[taker], &GIDS[maker]),
                    links::first_channel(&GIDS[maker], &GIDS[taker])
                )
            );
            assert_ne!(
                mounted.extension.channel() % 2,
                returned.extension.channel() % 2
            );
            let handle_back = reader(&session_back);
            let read = returned.reading(0, handle_back, 9, MIB + 1);
            returned.holds(&read, &files[maker]);

            // A second folder the maker mounts, of another share: three
            // channels on the one link, two served by the taker's end.
            let (writing, mut session_written) = pair.mount(
                scope,
                maker,
                &link,
                &written_share,
                &name("third"),
                &files[taker],
            );
            assert_eq!(writing.extension.channel(), mounted.extension.channel() + 2);
            let handle_written = writer(&session_written);
            // Both directions at once: a stream read each way, and a
            // write one way, more than a window of it.
            let one = mounted.reading(0, handle, 9, 3 * MIB + 5);
            let two = returned.reading(0, handle_back, 70_000, 3 * MIB + 1);
            let written: Vec<u8> = (0..12 * MIB + 70_001)
                .map(|at| pattern(at) ^ 0xa5)
                .collect();
            let wrote = writing.write(handle_written, 4097, &written);
            assert_eq!(wrote, (0, DONE | RESPONDED));
            mounted.holds(&one, &files[taker]);
            returned.holds(&two, &files[maker]);
            let stored = std::fs::read(&session_written.path).unwrap();
            assert_eq!(stored.len(), files[taker].len().max(4097 + written.len()));
            assert!(stored[4097..][..written.len()] == written[..]);
            assert!(stored[..4097] == files[taker][..4097]);
            // Two batches at once one way, while the other way reads back
            // what it wrote and streams.
            let first = returned.batching(0, &entries(handle_back, 4096, 5));
            let second = returned.batching(1, &entries(handle_back, MIB, 3));
            let read_back = writing.reading(0, handle_written, MIB, 2 * MIB);
            let stream = mounted.reading(1, handle, 5 * MIB, 4 * MIB + 3);
            writing.holds(&read_back, &stored);
            returned.holds(&second, &files[maker]);
            mounted.holds(&stream, &files[taker]);
            returned.holds(&first, &files[maker]);
            assert_eq!((link.retired(), far.retired()), (None, None));
            for agent in [A, B] {
                assert_eq!(pair.yards[agent].counts(), (1, 1));
            }

            // The maker's folders go, and their sessions: each end still
            // has the other folder's channel.
            drop((mounted, writing));
            for session in [&mut session, &mut session_written] {
                session.hangup();
                session.join();
            }
            assert_eq!((link.retired(), far.retired()), (None, None));
            let read = returned.reading(0, handle_back, MIB, MIB + 7);
            returned.holds(&read, &files[maker]);
            // The other folder goes: its channel was the last at its end.
            drop(returned);
            assert_eq!(far.retired(), Some(libc::ENOTCONN));
            ended(&far, &cable, taker);
            assert_eq!(link.retired(), None);
            session_back.hangup();
            session_back.join();
            assert_eq!(link.retired(), Some(libc::ENOTCONN));
            ended(&link, &cable, maker);
            assert!(pair.empty());

            // The next call makes a link again, whichever Mac asks.
            let (again, other_end) = pair.link(scope, &mut next, taker, &shares[maker]);
            assert_ne!(again.id(), link.id());
            for agent in [A, B] {
                assert_eq!(pair.yards[agent].counts(), (2, 1));
            }
            again.retire(libc::ECANCELED);
            ended(&again, &next, taker);
            other_end.retire(libc::ECANCELED);
            ended(&other_end, &next, maker);
        });
        assert!(pair.empty());
    }
}

/// Both Agents ask at one moment, and each has sent its link hello before
/// the other's arrives. B's arrives at A, whose own is in flight: A has
/// the lower GID and refuses it with EALREADY, with no queue pair created.
/// B then waits for the link A brings, and A's hello, which arrives at B
/// while it waits, is taken. One link results, which A made, and both
/// calls return it. Each Agent created one queue pair.
#[test]
fn hellos_that_cross_make_one_link_from_the_lower_gid() {
    let pair = Pair::new(PATIENT);
    let mut cable = Cable::new();
    let shares = [Pair::share(A), Pair::share(B)];
    let gates = [Arc::default(), Arc::default()];
    thread::scope(|scope| {
        let served = cable.queue_pair(B, &HIGH);
        let ports = [
            pair.port(scope, A, &shares[A], None, Some(&gates[A])),
            pair.port(scope, B, &shares[B], Some(served), Some(&gates[B])),
        ];
        let made = Handed(cable.queue_pair(A, &LOW));
        let (pair, ports) = (&pair, &ports);
        let (a, b) = thread::scope(|calls| {
            let from_a = calls.spawn(move || {
                let made = made;
                pair.ensure(A, &ports[B], Some(made.0))
            });
            let from_b = calls.spawn(move || pair.ensure(B, &ports[A], None));
            until("both hellos", || {
                ports[A].hello_sent() && ports[B].hello_sent()
            });
            for agent in [A, B] {
                let calling = pair.registry(agent).calling(&pair.key(agent));
                assert_eq!(calling, Some(false));
            }
            // B's hello arrives at A.
            gates[A].store(true, Relaxed);
            until("B's call to wait", || {
                pair.registry(B).calling(&pair.key(B)) == Some(true)
            });
            refused(&ports[A].join());
            assert!(!pair.registry(A).answers(&pair.key(A)));
            for agent in [A, B] {
                assert_eq!(pair.yards[agent].counts(), (0, 0));
            }
            assert!(!from_a.is_finished() && !from_b.is_finished());
            // A's hello arrives at B.
            gates[B].store(true, Relaxed);
            let a = from_a.join().unwrap().unwrap();
            (a, from_b.join().unwrap().unwrap())
        });
        assert_eq!(ports[B].join().len(), 1);
        settled(
            scope,
            pair,
            &cable,
            [&shares[A], &shares[B]],
            [&a, &b],
            "crossed",
        );
    });
}

/// Both Agents ask at one moment, and A's hello arrives at B first, while
/// B's own is in flight: B has the higher GID, takes it, and its own call
/// gives way. B's hello then arrives at A, which is still making the link:
/// A refuses it with EALREADY, and creates no queue pair for it. One link
/// results, which A made, and both calls return it.
#[test]
fn a_hello_that_arrives_while_the_lower_gid_still_makes_the_link_is_refused() {
    let pair = Pair::new(PATIENT);
    let mut cable = Cable::new();
    let shares = [Pair::share(A), Pair::share(B)];
    let gate = Arc::default();
    let creating = Hold::default();
    thread::scope(|scope| {
        let served = cable.queue_pair(B, &HIGH);
        let ports = [
            pair.port(scope, A, &shares[A], None, Some(&gate)),
            pair.port(scope, B, &shares[B], Some(served), None),
        ];
        let made = Handed(cable.queue_pair(A, &LOW));
        let (pair, ports, shares) = (&pair, &ports, &shares);
        let creating = &creating;
        let (a, b) = thread::scope(|calls| {
            let from_b = calls.spawn(move || pair.ensure(B, &ports[A], None));
            until("B's hello", || ports[A].hello_sent());
            // A's call is held where it creates its queue pair: B has
            // answered its hello by then, and A is still making the link.
            let from_a = calls.spawn(move || {
                let made = made;
                pair.ensure_with(A, &|_| ports[B].connect(), &shares[B].0, || {
                    creating.wait();
                    made.0
                })
            });
            creating.reached();
            assert!(pair.registry(B).answers(&pair.key(B)));
            assert_eq!(pair.registry(B).calling(&pair.key(B)), Some(true));
            assert_eq!(pair.registry(A).calling(&pair.key(A)), Some(false));
            assert_eq!(
                (pair.yards[A].counts(), pair.yards[B].counts()),
                ((0, 0), (1, 1))
            );
            // B's hello arrives at A. B's call, which had given way, reads
            // the refusal and lets its channel go.
            gate.store(true, Relaxed);
            until("B's channel's release", || ports[A].released() == 1);
            refused(&ports[A].join());
            assert!(!from_b.is_finished());
            assert_eq!(pair.yards[A].counts(), (0, 0));
            creating.release();
            let a = from_a.join().unwrap().unwrap();
            (a, from_b.join().unwrap().unwrap())
        });
        assert_eq!(ports[B].join().len(), 1);
        settled(
            scope,
            pair,
            &cable,
            [&shares[A], &shares[B]],
            [&a, &b],
            "still",
        );
    });
}

/// A's hello arrives at B while B's own call still opens its channel: B
/// takes it, and its own call gives way before it has sent anything. When
/// its channel is open it sends no hello on it, creates no queue pair, and
/// returns the link A made.
#[test]
fn a_call_that_gave_way_before_its_hello_sends_none() {
    let pair = Pair::new(PATIENT);
    let mut cable = Cable::new();
    let shares = [Pair::share(A), Pair::share(B)];
    let opening = Hold::default();
    thread::scope(|scope| {
        let served = cable.queue_pair(B, &HIGH);
        let ports = [
            pair.port(scope, A, &shares[A], None, None),
            pair.port(scope, B, &shares[B], Some(served), None),
        ];
        let made = cable.queue_pair(A, &LOW);
        let (pair, ports, shares) = (&pair, &ports, &shares);
        let opening = &opening;
        let (a, b) = thread::scope(|calls| {
            let from_b = calls.spawn(move || {
                let connect = |_: f64| {
                    opening.wait();
                    ports[A].connect()
                };
                let uncreated = || unreachable!("the link is the peer's to bring");
                pair.ensure_with(B, &connect, &shares[A].0, uncreated)
            });
            opening.reached();
            assert_eq!(pair.registry(B).calling(&pair.key(B)), Some(false));
            let a = pair.ensure(A, &ports[B], Some(made)).unwrap();
            assert_eq!(ports[B].join().len(), 1);
            assert_eq!(pair.registry(B).calling(&pair.key(B)), Some(true));
            assert!(!from_b.is_finished());
            opening.release();
            (a, from_b.join().unwrap().unwrap())
        });
        // B's channel carried nothing: A's share read no hello.
        assert_eq!(ports[A].join(), [(Vec::new(), 0)]);
        settled(
            scope,
            pair,
            &cable,
            [&shares[A], &shares[B]],
            [&a, &b],
            "unsent",
        );
    });
}

/// B's hello arrives at A while A's own call still opens its channel: A
/// has the lower GID and refuses it, though it has sent nothing yet. B
/// waits, A's hello goes out and is taken, and both calls return the link
/// A made.
#[test]
fn the_lower_gid_refuses_a_hello_before_it_has_sent_its_own() {
    let pair = Pair::new(PATIENT);
    let mut cable = Cable::new();
    let shares = [Pair::share(A), Pair::share(B)];
    let opening = Hold::default();
    thread::scope(|scope| {
        let served = cable.queue_pair(B, &HIGH);
        let ports = [
            pair.port(scope, A, &shares[A], None, None),
            pair.port(scope, B, &shares[B], Some(served), None),
        ];
        let made = Handed(cable.queue_pair(A, &LOW));
        let (pair, ports, shares) = (&pair, &ports, &shares);
        let opening = &opening;
        let (a, b) = thread::scope(|calls| {
            let from_a = calls.spawn(move || {
                let made = made;
                let connect = |_: f64| {
                    opening.wait();
                    ports[B].connect()
                };
                pair.ensure_with(A, &connect, &shares[B].0, || made.0)
            });
            opening.reached();
            let from_b = calls.spawn(move || pair.ensure(B, &ports[A], None));
            until("B's call to wait", || {
                pair.registry(B).calling(&pair.key(B)) == Some(true)
            });
            refused(&ports[A].join());
            assert_eq!(ports[B].connects(), 0);
            opening.release();
            let a = from_a.join().unwrap().unwrap();
            (a, from_b.join().unwrap().unwrap())
        });
        assert_eq!(ports[B].join().len(), 1);
        settled(
            scope,
            pair,
            &cable,
            [&shares[A], &shares[B]],
            [&a, &b],
            "early",
        );
    });
}

/// B asks while one of its shares answers A's link hello: its call waits
/// for that hello's link, opens no channel and sends no hello, and returns
/// the link A made once B's share has told A that it is up.
#[test]
fn a_call_made_while_the_peers_hello_is_answered_waits_for_its_link() {
    let pair = Pair::new(PATIENT);
    let mut cable = Cable::new();
    let shares = [Pair::share(A), Pair::share(B)];
    let creating = Hold::default();
    thread::scope(|scope| {
        let served = cable.queue_pair(B, &HIGH);
        let port = pair.port(scope, B, &shares[B], Some(served), None);
        let made = Handed(cable.queue_pair(A, &LOW));
        let (pair, port, shares) = (&pair, &port, &shares);
        let creating = &creating;
        let (a, b) = thread::scope(|calls| {
            let from_a = calls.spawn(move || {
                let made = made;
                pair.ensure_with(A, &|_| port.connect(), &shares[B].0, || {
                    creating.wait();
                    made.0
                })
            });
            creating.reached();
            assert!(pair.registry(B).answers(&pair.key(B)));
            let from_b = calls.spawn(move || {
                let unasked = |_: f64| unreachable!("the peer's hello is answered");
                let uncreated = || unreachable!("the link is the peer's to bring");
                pair.ensure_with(B, &unasked, &shares[A].0, uncreated)
            });
            until("B's call to wait", || {
                pair.registry(B).calling(&pair.key(B)) == Some(true)
            });
            creating.release();
            let a = from_a.join().unwrap().unwrap();
            (a, from_b.join().unwrap().unwrap())
        });
        assert_eq!(port.join().len(), 1);
        settled(
            scope,
            pair,
            &cable,
            [&shares[A], &shares[B]],
            [&a, &b],
            "answered",
        );
    });
}

/// B's hello is still on its way when A's hello has made the link, and
/// arrives at A once the link is up. A takes it as it takes any link hello
/// over a link that is up: its end retires, and its queue pair is destroyed
/// before the new one is created. B's hello is answered, so B's call goes
/// on: its end of the first link has no other end any more, retires, and
/// gives its queue pair up before B creates the new one. One link results,
/// the one the later hello made, both ends hold it, and neither Agent had
/// more than one queue pair alive at any moment.
#[test]
fn a_hello_that_arrives_after_the_link_is_up_replaces_it_at_both_ends() {
    let pair = Pair::new(PATIENT);
    let (mut first, mut second) = (Cable::new(), Cable::new());
    let shares = [Pair::share(A), Pair::share(B)];
    let serving = [Pair::share(A), Pair::share(B)];
    let gate = Arc::default();
    thread::scope(|scope| {
        let ports = [
            pair.port(
                scope,
                A,
                &shares[A],
                Some(second.queue_pair(A, &LOW)),
                Some(&gate),
            ),
            pair.port(scope, B, &shares[B], Some(first.queue_pair(B, &HIGH)), None),
        ];
        let later = Handed(second.queue_pair(B, &HIGH));
        let made = first.queue_pair(A, &LOW);
        let (pair, ports) = (&pair, &ports);
        let (a, answered, b) = thread::scope(|calls| {
            let from_b = calls.spawn(move || {
                let later = later;
                pair.ensure(B, &ports[A], Some(later.0))
            });
            until("B's hello", || ports[A].hello_sent());
            let a = pair.ensure(A, &ports[B], Some(made)).unwrap();
            assert_eq!(ports[B].join().len(), 1);
            let answered = pair.up(B).expect("B's end of the first link");
            assert_eq!(a.id(), answered.id());
            assert_eq!(pair.registry(B).calling(&pair.key(B)), Some(true));
            assert!(!from_b.is_finished());
            // B's hello arrives at A.
            gate.store(true, Relaxed);
            (a, answered, from_b.join().unwrap().unwrap())
        });
        assert_eq!(ports[A].join().len(), 1);
        let replaced = pair.up(A).expect("A's end of the second link");
        assert_eq!(
            (b.origin(), replaced.origin()),
            (Origin::Made, Origin::Answered)
        );
        assert_eq!(b.id(), replaced.id());
        assert_ne!(b.id(), a.id());
        assert!(Arc::ptr_eq(&pair.up(B).unwrap(), &b));
        assert_eq!(
            (a.retired(), answered.retired()),
            (Some(libc::ESTALE), Some(libc::ESTALE))
        );
        // Each end destroyed the first link's queue pair before it
        // created the second's.
        for agent in [A, B] {
            assert_eq!(pair.yards[agent].counts(), (2, 1), "agent {agent}");
        }
        ended(&a, &first, A);
        ended(&answered, &first, B);
        let links = [&replaced, &b];
        reads_both_ways(scope, pair, [&serving[A], &serving[B]], links, "late");
        ended(&replaced, &second, A);
        ended(&b, &second, B);
    });
    assert!(pair.empty());
}

/// A Mac that lost its end of the link makes the link again. The other
/// Mac's end is still up, with channels of both kinds on it: the session
/// of the folder the first Mac mounted, and the folder it mounts itself.
/// The link hello retires that end before the new queue pair is created:
/// the session ends as one whose lane failed, the folder's region reads
/// lost, and the old queue pair goes once both let go. Until then that
/// Mac has two queue pairs alive. The new link serves both ways.
#[test]
fn a_link_hello_over_a_link_that_is_up_ends_its_channels_of_both_kinds() {
    let files = [other(), file()];
    let pair = Pair::new(PATIENT);
    let (mut old, mut new) = (Cable::new(), Cable::new());
    // The shares of each Agent: the one each first folder is of, and the
    // one each second is of.
    let shares = [
        [Pair::share(A), Pair::share(A)],
        [Pair::share(B), Pair::share(B)],
    ];
    thread::scope(|scope| {
        let (lost, stale) = pair.link(scope, &mut old, A, &shares[B][0]);
        let (from_b, mut session_b) =
            pair.mount(scope, A, &lost, &shares[B][0], "over-first", &files[B]);
        let (from_a, mut session_a) =
            pair.mount(scope, B, &stale, &shares[A][0], "over-second", &files[A]);
        let read = from_b.reading(0, reader(&session_b), 0, MIB);
        from_b.holds(&read, &files[B]);
        let read = from_a.reading(0, reader(&session_a), 0, MIB);
        from_a.holds(&read, &files[A]);

        // A's end goes, alone: its folder reads lost, and the session it
        // served ends as one whose lane failed.
        lost.retire(libc::EIO);
        assert_eq!(from_b.state(), (LOST, libc::EIO as u32));
        session_a.join();
        drop(from_b);
        ended(&lost, &old, A);
        assert_eq!(stale.retired(), None);
        assert_eq!(from_a.state(), (ATTACHED, 0));

        // A makes the link again, at another share's port.
        let (link, served) = pair.link(scope, &mut new, A, &shares[B][1]);
        assert_eq!(stale.retired(), Some(libc::ESTALE));
        assert_ne!(link.id(), lost.id());
        assert_eq!(from_a.state(), (LOST, libc::ESTALE as u32));
        // No test closed its TLS channel: its lane's end ended it.
        session_b.join();
        // B's old queue pair was alive when its new one was created: the
        // folder that was on it had not let go.
        assert_eq!(
            (pair.yards[A].counts(), pair.yards[B].counts()),
            ((2, 1), (2, 2))
        );
        drop(from_a);
        ended(&stale, &old, B);
        assert_eq!(pair.yards[B].alive(), 1);

        let again = [&shares[A][1], &shares[B][1]];
        reads_both_ways(scope, &pair, again, [&link, &served], "over-again");
        ended(&link, &new, A);
        ended(&served, &new, B);
    });
    assert!(pair.empty());
}

/// How the links of a registry wait whose time only its test moves: they
/// sleep as soon as nothing happens, turn every millisecond, and allow ten
/// seconds of `clock`.
fn scripted(clock: fn() -> f64) -> links::Timing {
    links::Timing {
        warm: 0.,
        stall: 10.,
        clock,
        ..QUICK
    }
}
/// Lets each link check at the scripted clock as it reads now, so what a
/// channel of it has expected since counts from now at the latest, then
/// moves the clock to 9.999 s, where nothing that waits ten seconds has
/// ended, lets each link check again, and moves it past ten seconds.
fn ten_seconds(clock: &AtomicU64, links: &[&Arc<links::Handle>], still: impl Fn()) {
    checked(links);
    clock.store(9_999, Ordering::SeqCst);
    checked(links);
    still();
    clock.store(10_001, Ordering::SeqCst);
}
/// Waits until each link checked with the clock as it read after this
/// call, or retired: of the checks that begin from here, the second read
/// the clock after the first began. A link checks before each sleep, and
/// once per CHECK_POLLS turns while a channel holds it polling.
fn checked(links: &[&Arc<links::Handle>]) {
    for link in links {
        let target = link.checks() + 2;
        until("check", || {
            link.checks() >= target || link.retired().is_some()
        });
    }
}

/// A cell whose header is damaged on the wire retires the link at the end
/// it lands at: every channel there ends, of both kinds, the folder that
/// Mac mounts as lost and the session it serves as one whose lane failed.
/// Nothing fails a check at the other end, and its link stays up until its
/// channels have gone, each by its own rule: the folder it mounts, whose
/// request gets no answer, closes alone after ten seconds, and the session
/// it serves ends with its TLS channel, which the lost folder's extension
/// closes. Its last channel's detach then retires that end.
#[test]
fn a_damaged_cell_ends_the_channels_of_both_kinds_at_both_ends() {
    static CLOCK: AtomicU64 = AtomicU64::new(0);
    fn clock() -> f64 {
        CLOCK.load(Ordering::SeqCst) as f64 / 1000.
    }
    let files = [other(), file()];
    let pair = Pair::new(scripted(clock));
    let mut cable = Cable::new();
    let shares = [Pair::share(A), Pair::share(B)];
    thread::scope(|scope| {
        let (a, b) = pair.link(scope, &mut cable, A, &shares[B]);
        let (from_b, mut session_b) =
            pair.mount(scope, A, &a, &shares[B], "fault-first", &files[B]);
        let (from_a, mut session_a) =
            pair.mount(scope, B, &b, &shares[A], "fault-second", &files[A]);
        let handle_a = reader(&session_a);
        let read = from_b.reading(0, reader(&session_b), 0, MIB);
        from_b.holds(&read, &files[B]);
        let read = from_a.reading(0, handle_a, 0, MIB);
        from_a.holds(&read, &files[A]);

        // The next cell B sends no longer decodes when it lands: the
        // REQUEST of the folder B mounts.
        let armed = Arc::new(AtomicBool::new(true));
        let once = Arc::clone(&armed);
        cable.wire.tap(move |end, bytes| {
            if end == B && once.swap(false, Relaxed) {
                bytes[0] ^= 0x80;
            }
            Fate::Deliver
        });
        let asked = from_a.reading(0, handle_a, 4096, MIB);
        until("A's end to retire", || a.retired().is_some());
        assert!(!armed.load(Relaxed));
        assert_eq!(a.retired(), Some(libc::EPROTO));
        assert_eq!(from_b.state(), (LOST, libc::EPROTO as u32));
        // No test closed its TLS channel: its lane's end ended it.
        session_a.join();
        drop(from_b);
        ended(&a, &cable, A);

        // B's end: its folder's request gets no answer.
        assert_eq!(b.retired(), None);
        ten_seconds(&CLOCK, &[&b], || {
            assert_eq!(from_a.state(), (ATTACHED, 0));
        });
        // The silence is the server's, and B's link is up: faulted.
        let faulted = crate::region::TLRegionStateFaulted;
        until("the folder's end", || from_a.state().0 == faulted);
        assert_eq!(from_a.state(), (faulted, libc::ETIMEDOUT as u32));
        assert_eq!(from_a.done(asked.seat, asked.id), None);
        assert_eq!(b.retired(), None);
        session_b.hangup();
        session_b.join();
        assert_eq!(b.retired(), None);
        drop(from_a);
        assert_eq!(b.retired(), Some(libc::ENOTCONN));
        ended(&b, &cable, B);
    });
    assert!(pair.empty());
}

/// One direction's client goes silent: A's channel of a folder it mounts
/// takes every cell of a read and sends no closing ACK, so B's session has
/// sent every cell and hears nothing more. Here that channel is a scripted
/// one, which holds its ACK back; a cell lost on the wire would be a gap
/// in the link's count of cells, and retire the link. The other direction
/// goes on meanwhile. After ten seconds B's link closes that session's
/// channel, alone: the session ends as one whose lane ended, and the link,
/// the folder B mounts and the session A serves for it are as they were,
/// and go on reading.
#[test]
fn a_silent_client_ends_its_own_channel_and_the_other_direction_goes_on() {
    static CLOCK: AtomicU64 = AtomicU64::new(0);
    fn clock() -> f64 {
        CLOCK.load(Ordering::SeqCst) as f64 / 1000.
    }
    let files = [other(), file()];
    let pair = Pair::new(scripted(clock));
    let mut cable = Cable::new();
    let shares = [Pair::share(A), Pair::share(B)];
    thread::scope(|scope| {
        let (a, b) = pair.link(scope, &mut cable, A, &shares[B]);
        // The folder A mounts: its session at B, and A's channel of it
        // under the number that session's config names.
        let server = (Arc::clone(&shares[B].0), shares[B].1);
        let mut session_b = Attached::on(
            scope,
            pair.registry(B),
            server,
            "silent-first",
            &files[B],
            |server| pair.views[A].attaching(server, *a.id()),
        );
        let (status, number, id) = session_b.config();
        assert_eq!((status, number, id), (0, 2, *a.id()));
        let reads = Arc::new(Mutex::new(Reads {
            file: Arc::clone(&files[B]),
            queue: VecDeque::new(),
            open: None,
            acks: VecDeque::new(),
            hold: true,
            stray: false,
            done: Vec::new(),
            ended: Vec::new(),
        }));
        a.attach_as(number, Box::new(Reading(Arc::clone(&reads))))
            .unwrap();
        let handle_b = session_b.accepted();
        let (from_a, mut session_a) =
            pair.mount(scope, B, &b, &shares[A], "silent-second", &files[A]);
        let handle_a = reader(&session_a);

        // A's channel reads, checks every cell, and keeps its ACK.
        let length = MIB + 3;
        reads
            .lock()
            .unwrap()
            .queue
            .push_back((101, handle_b, 4096, length));
        a.wake();
        until("every cell of the read", || {
            reads.lock().unwrap().done == [(101, Ok(length))]
        });
        // The other direction goes on while B's session waits.
        for round in 0..3 {
            let read = from_a.reading(round % 2, handle_a, round * 4096, MIB + round);
            from_a.holds(&read, &files[A]);
        }
        let running = |session: &Attached<'_>| !session.thread.as_ref().unwrap().is_finished();
        ten_seconds(&CLOCK, &[&a, &b], || {
            assert!(running(&session_b));
        });
        // No test closed its TLS channel: its channel's end ended it.
        session_b.join();
        assert_eq!((a.retired(), b.retired()), (None, None));
        assert!(running(&session_a));
        assert_eq!(from_a.state(), (ATTACHED, 0));
        // Nothing told A's channel, which expects no cell.
        assert_eq!(reads.lock().unwrap().ended, []);
        for round in 0..3 {
            let read = from_a.reading(round % 2, handle_a, MIB + round * 70_000, MIB + round);
            from_a.holds(&read, &files[A]);
        }

        // A's channel goes: A's end still has the session it serves.
        assert_eq!(a.detach(number), Ok(()));
        assert_eq!((a.retired(), b.retired()), (None, None));
        // B's folder was the last channel at its end.
        drop(from_a);
        assert_eq!(b.retired(), Some(libc::ENOTCONN));
        ended(&b, &cable, B);
        session_a.hangup();
        session_a.join();
        assert_eq!(a.retired(), Some(libc::ENOTCONN));
        ended(&a, &cable, A);
    });
    assert!(pair.empty());
}

#[path = "link_life_tests.rs"]
mod link_life_tests;
