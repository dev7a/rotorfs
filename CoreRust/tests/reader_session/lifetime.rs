//! The read family's lifetime: a failure a lane's stream publishes while an
//! operation drains it, the native owner a stream job holds, a join of
//! another reader's executor, cleanup of a whole family, and the striped
//! scheduler's demand-sized ranges.
use crate::{
    broker::{Credential, Server, Spy, broker, install},
    core::{DEALLOCATED, Options, Reader},
    hooks::{JOIN_QUEUE, JOINED, POLL_MILLISECONDS, STREAM_QUEUE, Signal},
    peer::{Control, File, Lane, eventually, serve_lane},
    verbs::{Endpoint, ProofFault},
};
use rotorfs_core::protocol;
use std::{
    ffi::CStr,
    os::{fd::IntoRawFd, unix::net::UnixStream},
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
        mpsc,
    },
    thread,
    time::Duration,
};

const MIB: u64 = 1 << 20;
const STRIPE: u64 = protocol::TLShareReadStripeBytes as u64;
/// The file the cases read, behind handle 123.
fn file(size: u64) -> Vec<File> {
    vec![File {
        path: b"/file",
        handle: 123,
        size,
    }]
}

/// A striped RDMA family: a primary over the test route, with `count` read
/// lanes, whose other lanes the broker's LANE0n sockets admit, each over a
/// route of its own. Each member's control channel is served: the
/// primary's answers for `files`, a lane's only takes doorbells; each
/// member's queue pair serves its lane's bytes of `files`.
pub(crate) struct Family {
    pub(crate) primary: Reader,
    pub(crate) control: Control,
    pub(crate) lanes: Vec<Reader>,
    pub(crate) lane_controls: Vec<Control>,
}
impl Family {
    pub(crate) fn new(options: Options, count: u8, files: Vec<File>) -> Self {
        Self::with_page(options, count, files, None)
    }
    /// A family as `new` makes one, whose primary keeps its performance page
    /// at `telemetry`.
    pub(crate) fn with_page(
        mut options: Options,
        count: u8,
        files: Vec<File>,
        telemetry: Option<&CStr>,
    ) -> Self {
        options.lanes = count.into();
        let (trust, share, writable) = (options.trust, options.share, options.write);
        let lane = move |index| Lane {
            index,
            count,
            writable,
            status: 0,
            fault: ProofFault::None,
        };
        let (client, mut peer) = UnixStream::pair().unwrap();
        let server = thread::spawn(move || {
            serve_lane(&mut peer, trust, share, lane(0), None);
            peer
        });
        let primary = Reader::connect_with(options, client.into_raw_fd(), telemetry)
            .expect("the primary connects");
        let control = Control::serve(server.join().unwrap(), files.clone());
        let sockets: Vec<Vec<u8>> = (1..count)
            .map(|index| broker().socket(&format!("LANE0{index}")))
            .collect();
        let spy = install(Spy::new(options.connection));
        let (sent, served) = mpsc::channel();
        spy.respond(move |ask| {
            let index: u8 = ask.socket["LANE0".len()..].parse().expect("a lane socket");
            let mut credential = Credential::lane(trust, share, index);
            credential.writable = writable;
            let sent = sent.clone();
            let server: Server = Box::new(move |mut peer: UnixStream| {
                serve_lane(&mut peer, trust, share, lane(index), None);
                sent.send((index, Control::doorbells(peer))).unwrap();
            });
            Some((credential, Some(server)))
        });
        primary.admit(&sockets).expect("the lanes are admitted");
        let mut lane_controls: Vec<(u8, Control)> = (1..count)
            .map(|_| served.recv_timeout(Duration::from_secs(2)).unwrap())
            .collect();
        lane_controls.sort_by_key(|(index, _)| *index);
        let family = Self {
            primary,
            control,
            lanes: Reader::admitted(count as usize - 1),
            lane_controls: lane_controls
                .into_iter()
                .map(|(_, control)| control)
                .collect(),
        };
        for (lane, endpoint) in family.endpoints().into_iter().enumerate() {
            endpoint.serve_files(&files, count.into(), lane as u32);
        }
        family
    }
    /// Every member's endpoint, the primary's first.
    pub(crate) fn endpoints(&self) -> Vec<&'static Endpoint> {
        self.members().into_iter().map(Reader::endpoint).collect()
    }
    /// The bytes the family's READs asked for and the payload bytes
    /// delivered, over every member.
    pub(crate) fn traffic(&self) -> (u64, u64) {
        self.endpoints()
            .iter()
            .map(|endpoint| endpoint.traffic())
            .fold((0, 0), |(a, b), (asked, delivered)| {
                (a + asked, b + delivered)
            })
    }
    /// The family's members, the primary first.
    pub(crate) fn members(&self) -> Vec<&Reader> {
        std::iter::once(&self.primary).chain(&self.lanes).collect()
    }
    /// Waits until no stream of `members` has work in flight: each one's
    /// stream queue is fenced, and a further round finds nothing new.
    pub(crate) fn settle(members: &[&Reader]) {
        let snapshot = || -> Vec<(u32, bool)> {
            members
                .iter()
                .map(|member| {
                    let endpoint = member.endpoint();
                    (endpoint.frames(), endpoint.awaiting_ack())
                })
                .collect()
        };
        let mut last = Vec::new();
        for _ in 0..100 {
            for member in members {
                member.queue(STREAM_QUEUE).fence();
            }
            let now = snapshot();
            if now == last && now.iter().all(|(_, awaiting)| !awaiting) {
                return;
            }
            last = now;
        }
        panic!("the streams settled");
    }
    /// Reads `[from, to)` of handle 123 in 1 MiB pieces, each checked.
    pub(crate) fn read_forward(&self, from: u64, to: u64) {
        for offset in (from..to).step_by(MIB as usize) {
            let bytes = self
                .primary
                .read(123, offset, MIB as usize)
                .expect("a forward read");
            assert!(bytes.iter().all(|byte| *byte == 0));
        }
    }
}

/// A producer can fail while a metadata operation or a parallel write waits
/// to drain it. The drain keeps that failure and refuses the operation
/// before anything is sent on any lane's channel, whose session is then
/// ended and reported once. The failure can also come before the operation
/// starts, when it must not be cleared or answered with a second request.
pub(crate) fn background_failure_during_drain() {
    POLL_MILLISECONDS.store(60_000, Ordering::SeqCst);
    for mode in 0..3 {
        let parallel = mode == 1;
        let options = Options::rdma(true);
        let family = if parallel {
            Family::new(options, 2, file(256 * MIB))
        } else {
            let (primary, control) = crate::peer::rdma_session(options, file(256 * MIB));
            Family {
                primary,
                control,
                lanes: Vec::new(),
                lane_controls: Vec::new(),
            }
        };
        let reader = &family.primary;
        assert_eq!(reader.open(b"/file", true).handle, 123);
        // Dense forward reads establish read-ahead. The producer is the
        // family's last member: a read of its next MiB, its read-ahead
        // settled, then a read of the MiB after, which that read-ahead holds
        // and whose next speculative READ's post is held.
        family.read_forward(0, 64 * MIB);
        let producer = family.lanes.last().unwrap_or(reader);
        let next = if parallel { 17 * STRIPE } else { 64 * MIB };
        family.read_forward(next, next + MIB);
        Family::settle(&family.members());
        let hold = producer.endpoint().hold_post();
        family.read_forward(next + MIB, next + 2 * MIB);
        assert!(hold.entered.wait(2.0), "the producer posts its next READ");
        let spy = install(Spy::new(options.connection));
        let failure = if mode == 2 {
            // The failure comes first: admission under the condition must
            // neither clear it nor start a second request.
            hold.release.signal();
            producer.queue(STREAM_QUEUE).fence();
            reader.stat(b"/file").failure
        } else {
            JOIN_QUEUE.store(producer.queue(STREAM_QUEUE).0, Ordering::SeqCst);
            thread::scope(|scope| {
                let operation = scope.spawn(|| {
                    if parallel {
                        let payload = vec![0u8; 2 * protocol::TLSharePayloadBytes as usize];
                        let written = reader.write(123, 0, &[&payload], 0);
                        assert!(!written.success);
                        assert_eq!(written.written.unwrap_or(0), 0);
                        written
                            .error
                            .map(|(code, text)| (code, text.unwrap_or_default()))
                    } else {
                        reader.stat(b"/file").failure
                    }
                });
                assert!(
                    JOINED.wait(2.0),
                    "the operation reached the producer's join"
                );
                assert!(
                    !operation.is_finished(),
                    "the operation waits for the producer"
                );
                hold.release.signal();
                operation.join().unwrap()
            })
        };
        assert_eq!(
            failure.map(|(code, _)| code),
            Some(libc::EIO),
            "mode {mode}"
        );
        assert!(reader.failed());
        assert_eq!((spy.terminal(), spy.credentials()), (1, 0));
        // No metadata request or write escaped: the channels end with
        // nothing but doorbells, and no lane's uplink carried a WRITE.
        family.control.assert_closed();
        for control in &family.lane_controls {
            control.assert_closed();
        }
        for endpoint in family.endpoints() {
            assert_eq!(endpoint.writes(), (0, 0));
        }
        reader.invalidate();
    }
    POLL_MILLISECONDS.store(20, Ordering::SeqCst);
}

/// A stream job holds the native owner from its submission through its
/// return: with the case's last reference gone, the owner lives until the
/// held stream returns, and its final release then destroys the reader on
/// the stream's own executor. Being on some reader's executor never skips
/// the join of another reader's: a metadata operation submitted to one
/// reader's stream queue waits for the other's held stream, whose failure
/// then ends it before its request is sent.
pub(crate) fn worker_owner_lifetime_and_cross_lane_join() {
    POLL_MILLISECONDS.store(60_000, Ordering::SeqCst);
    let held_reader = |options: Options| {
        let (reader, control) =
            crate::peer::rdma_session(options, file(66 * protocol::TLRangePayloadBytes as u64));
        assert_eq!(reader.open(b"/file", false).handle, 123);
        crate::transport::prime(&reader, 123);
        let hold = reader.endpoint().hold_post();
        crate::transport::start_read_ahead(&reader, 123);
        assert!(hold.entered.wait(2.0), "the stream posts its next READ");
        (reader, control, hold)
    };
    let (reader, control, hold) = held_reader(Options::rdma(false));
    let weak = reader.weak();
    let deallocated = DEALLOCATED.load(Ordering::SeqCst);
    drop(reader);
    // Only the stream job's retain keeps the owner.
    assert!(weak.alive());
    assert_eq!(DEALLOCATED.load(Ordering::SeqCst), deallocated);
    hold.release.signal();
    assert!(eventually(2.0, || !weak.alive()));
    assert!(eventually(2.0, || DEALLOCATED.load(Ordering::SeqCst)
        == deallocated + 1));
    control.assert_closed();

    let (other, other_control) = crate::peer::rdma_session(
        Options::rdma(false),
        file(66 * protocol::TLRangePayloadBytes as u64),
    );
    let options = Options::rdma(false);
    let (reader, control, hold) = held_reader(options);
    let spy = install(Spy::new(options.connection));
    let reader = Arc::new(reader);
    let (sent, received) = mpsc::channel();
    JOIN_QUEUE.store(reader.queue(STREAM_QUEUE).0, Ordering::SeqCst);
    {
        let reader = Arc::clone(&reader);
        other.queue(STREAM_QUEUE).submit(move || {
            sent.send(reader.stat(b"").failure).unwrap();
        });
    }
    assert!(JOINED.wait(2.0), "the operation joins the other executor");
    assert!(received.recv_timeout(Duration::from_millis(50)).is_err());
    hold.release.signal();
    let failure = received.recv_timeout(Duration::from_secs(2)).unwrap();
    // The joined producer's failure ends the lookup before it is sent.
    assert_eq!(failure.map(|(code, _)| code), Some(libc::EIO));
    assert!(reader.failed());
    assert_eq!((spy.terminal(), spy.credentials()), (1, 0));
    control.assert_closed();
    reader.invalidate();
    other.quiesce();
    other_control.assert_closed();
    POLL_MILLISECONDS.store(20, Ordering::SeqCst);
}

/// The primary owns its lanes: invalidating it stops every lane's worker
/// and cancels every lane's channel before it retires any lane, each lane's
/// transport is retired once, and the lanes go with the family. Each lane
/// reads ahead with its delivery held: the first lane's is released when
/// cleanup reaches its join; when the first lane retires its resources, the
/// second lane's channel has ended and its worker is stopped, so the
/// delivery it releases then is published nowhere and asks the server for
/// nothing more.
pub(crate) fn reader_owns_lane_membership() {
    let family = Family::new(Options::rdma(false), 3, file(256 * MIB));
    let reader = &family.primary;
    assert_eq!(reader.open(b"/file", false).handle, 123);
    family.read_forward(0, 64 * MIB);
    // Stripes 16 and 17 belong to the first and second lane, at 20 MiB of
    // each: a demand read there fetches that MiB, then the MiB after it
    // ahead, whose delivery is held.
    let mut holds = Vec::new();
    for (lane, stripe) in [(0usize, 16u64), (1, 17)] {
        let hold = family.lanes[lane].endpoint().hold_read(21 * MIB);
        family.read_forward(stripe * STRIPE, stripe * STRIPE + MIB);
        assert!(hold.entered.wait(2.0), "lane {lane} reads ahead");
        holds.push(hold);
    }
    let endpoints: Vec<&'static Endpoint> = family.lanes.iter().map(Reader::endpoint).collect();
    let weak: Vec<_> = family.lanes.iter().map(Reader::weak).collect();
    let first_queue = family.lanes[0].queue(STREAM_QUEUE);
    let second_queue = family.lanes[1].queue(STREAM_QUEUE);
    let Family {
        primary,
        control,
        lanes,
        lane_controls,
    } = family;
    let lane_controls = Arc::new(lane_controls);
    drop(lanes);
    let checked = Arc::new(AtomicUsize::new(0));
    {
        let (lane_controls, checked, second) = (
            Arc::clone(&lane_controls),
            Arc::clone(&checked),
            Arc::clone(&holds[1]),
        );
        let frames = endpoints[1].frames();
        let second_endpoint = endpoints[1];
        endpoints[0].inspect(move || {
            if checked.fetch_add(1, Ordering::SeqCst) != 0 {
                return;
            }
            // Every lane's channel ended before the first retirement: each
            // lane's server reads its end, past the doorbells the lane rang
            // before, while this check holds the cleanup.
            for control in lane_controls.iter() {
                assert!(
                    eventually(2.0, || control.reached_end()),
                    "every lane's channel was cancelled"
                );
            }
            // And every lane's worker was stopped: the second lane's
            // released stream publishes nothing and sends no ACK.
            second.release.signal();
            let returned = Arc::new(Signal::new());
            {
                let returned = Arc::clone(&returned);
                second_queue.submit(move || returned.signal());
            }
            assert!(returned.wait(2.0), "the second lane's stream returned");
            assert_eq!(
                second_endpoint.frames(),
                frames,
                "a stopped stream asks nothing"
            );
        });
    }
    JOIN_QUEUE.store(first_queue.0, Ordering::SeqCst);
    let primary = Arc::new(primary);
    let invalidating = {
        let primary = Arc::clone(&primary);
        thread::spawn(move || primary.invalidate())
    };
    assert!(JOINED.wait(2.0), "cleanup joins the first lane's executor");
    holds[0].release.signal();
    invalidating.join().unwrap();
    assert!(checked.load(Ordering::SeqCst) > 0, "the first lane retired");
    for endpoint in &endpoints {
        assert_eq!(endpoint.trace(), "QMSRPCL", "each lane retired once");
        endpoint.inspect(|| {});
    }
    // The family released its lanes.
    for lane in &weak {
        assert!(eventually(2.0, || !lane.alive()));
    }
    control.assert_closed();
    for control in lane_controls.iter() {
        control.assert_closed();
    }
}

/// The striped scheduler fetches what each read demands and no more: a
/// one-byte read in one lane's stripe asks that lane for one byte, a read
/// across two stripes one byte of each lane, and a read the cache misses
/// after a drain (a root lookup, which joins every lane's producer and
/// resets the family's cache) is a new arrival. A complete range ahead of
/// the reader, never consumed, does not hold up a backward miss on its
/// lane. A close goes out on the primary's channel once the scheduler has
/// drained.
pub(crate) fn striped_bank_scheduler() {
    for count in 2..=4u8 {
        for scenario in 0..4 {
            let family = Family::new(Options::rdma(false), count, file(4 << 30));
            let reader = &family.primary;
            assert_eq!(reader.open(b"/file", false).handle, 123);
            let drain = || assert!(reader.stat(b"").failure.is_none(), "the drain's lookup");
            let since = |before: (u64, u64)| {
                let now = family.traffic();
                (now.0 - before.0, now.1 - before.1)
            };
            let mut byte = [0u8; 1];
            if scenario == 1 || scenario == 2 {
                reader.read_into(123, 0, &mut byte).unwrap();
                drain();
            }
            let before = family.traffic();
            reader.read_into(123, STRIPE, &mut byte).unwrap();
            if scenario >= 2 {
                drain();
                assert_eq!(since(before), (1, 1), "{count} lanes, scenario {scenario}");
            }
            if scenario == 2 {
                // The primary's next stripe, a MiB of it read whole: a
                // complete range ahead of a backward miss on the same lane.
                let ahead = u64::from(count) * STRIPE;
                reader.read_into(123, ahead, &mut []).unwrap();
                let mut sample = vec![0u8; protocol::TLSharePayloadBytes as usize];
                reader.read_into(123, ahead, &mut sample).unwrap();
                // A completed read admits at most the bounded two-range
                // prefetch chain: fence each possible successor.
                for _ in 0..3 {
                    reader.queue(STREAM_QUEUE).fence();
                }
            }
            thread::scope(|scope| {
                let done = Arc::new(Signal::new());
                {
                    let done = Arc::clone(&done);
                    scope.spawn(move || {
                        let mut output = [0u8; 1];
                        reader.read_into(123, 0, &mut output).unwrap();
                        drain();
                        done.signal();
                    });
                }
                assert!(done.wait(2.0), "the backward miss finishes");
            });
            if scenario != 2 {
                assert_eq!(since(before), (2, 2), "{count} lanes, scenario {scenario}");
            }
            if scenario == 3 {
                let before = family.traffic();
                let mut crossing = [0u8; 2];
                reader.read_into(123, STRIPE - 1, &mut crossing).unwrap();
                drain();
                assert_eq!(since(before), (2, 2), "{count} lanes, crossing");
            }
            let closed = reader.metadata(
                rotorfs_core::protocol::Request {
                    operation: protocol::TLShareOperationClose,
                    handle: 123,
                    ..Default::default()
                },
                b"",
                b"",
            );
            assert!(closed.failure.is_none());
            reader.quiesce();
            family.control.assert_closed();
            for control in &family.lane_controls {
                control.assert_closed();
            }
        }
    }
}
