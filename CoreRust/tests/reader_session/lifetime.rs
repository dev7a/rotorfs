//! The read family's lifetime: a failure a lane's stream publishes while an
//! operation drains it, the native owner a stream job holds, a join of
//! another reader's executor, cleanup of a whole family, and the striped
//! scheduler's demand-sized ranges.
use crate::{
    agent::{Folder, Peer, Route},
    broker::{Credential, Server, Spy, broker, install},
    core::{DEALLOCATED, Options, Reader},
    hooks::{JOIN_QUEUE, JOINED, RESUME_QUEUE, STREAM_QUEUE, Signal, hold_polls, polls},
    peer::{
        Control, FIRST, File, Lane, Session, admit, admit_writer, assert_peer_closed, attach,
        device, eventually, hold_queue, rdma_session, rdma_session_with, received, released,
        settle,
    },
    verbs::{Damage, Endpoint},
};
use rotorfs_core::protocol;
use std::{
    ffi::CStr,
    os::unix::net::UnixStream,
    sync::{Arc, atomic::Ordering, mpsc},
    thread,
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
/// route of its own. Every member's lane attaches a folder of its own, on a
/// link over its own route to the family's peer. Each member's control
/// channel is served: the primary's answers for `files`, a lane's only
/// takes doorbells; each member's link serves its lane's bytes of `files`.
pub(crate) struct Family {
    pub(crate) primary: Reader,
    pub(crate) control: Control,
    pub(crate) lanes: Vec<Reader>,
    pub(crate) lane_controls: Vec<Control>,
    /// The folder the Agent holds for each member, the primary's first.
    pub(crate) folders: Vec<Folder>,
    /// The family's write lanes, in its members' order, once `admit_writers`
    /// admitted them: each one's reader, the folder the Agent holds for it
    /// and the share server's end of its control channel.
    pub(crate) writers: Vec<Reader>,
    pub(crate) writer_folders: Vec<Folder>,
    pub(crate) writer_peers: Vec<UnixStream>,
    /// The peer every member's link goes to.
    pub(crate) peer: Peer,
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
        let primary = rdma_session_with(options, files.clone(), telemetry);
        let peer = primary.peer;
        let sockets: Vec<Vec<u8>> = (1..count)
            .map(|index| broker().socket(&format!("LANE0{index}")))
            .collect();
        let spy = install(Spy::new(options.connection));
        let (sent, served) = mpsc::channel();
        spy.respond(move |ask| {
            let index: u8 = ask.socket["LANE0".len()..].parse().expect("a lane socket");
            // The Agent attaches the lane before it hands over the credential.
            let folder = attach(peer, trust, share, &Route::lane(index));
            let mut credential = Credential::lane(trust, share, index);
            credential.writable = writable;
            credential.folder = Some(folder.clone());
            let sent = sent.clone();
            let server: Server = Box::new(move |mut stream: UnixStream| {
                let lane = Lane::of(index, count, writable);
                admit(&mut stream, trust, share, lane, &folder);
                sent.send((index, Control::doorbells(stream), folder))
                    .unwrap();
            });
            Some((credential, Some(server)))
        });
        primary
            .reader
            .admit(&sockets)
            .expect("the lanes are admitted");
        let mut admitted: Vec<(u8, Control, Folder)> =
            (1..count).map(|_| received(&served)).collect();
        admitted.sort_by_key(|(index, ..)| *index);
        let mut family = Self::of(primary);
        family.lanes = Reader::admitted(count as usize - 1);
        for (_, control, folder) in admitted {
            family.lane_controls.push(control);
            family.folders.push(folder);
        }
        for (lane, endpoint) in family.endpoints().into_iter().enumerate() {
            endpoint.serve_files(&files, count.into(), lane as u32);
        }
        family
    }
    /// The family of a primary alone.
    pub(crate) fn of(primary: Session) -> Self {
        Self {
            primary: primary.reader,
            control: primary.control,
            lanes: Vec::new(),
            lane_controls: Vec::new(),
            folders: vec![primary.folder],
            writers: Vec::new(),
            writer_folders: Vec::new(),
            writer_peers: Vec::new(),
            peer: primary.peer,
        }
    }
    /// Admits a write lane beside each member, which the broker's WRITEn
    /// sockets admit: the Agent attaches each one's folder to its member's
    /// link, the share server names the link's next channel for it, and
    /// each link's device takes the family's WRITEs on that channel from
    /// here. The family's session writes (`options.write`).
    pub(crate) fn admit_writers(&mut self, options: Options) {
        let count = self.folders.len() as u8;
        let (trust, share, peer) = (options.trust, options.share, self.peer);
        let sockets: Vec<Vec<u8>> = (0..count)
            .map(|index| broker().socket(&format!("WRITE{index}")))
            .collect();
        let spy = install(Spy::new(options.connection));
        let (sent, served) = mpsc::channel();
        spy.respond(move |ask| {
            let index: u8 = ask.socket["WRITE".len()..]
                .parse()
                .expect("a write lane socket");
            assert!(ask.write, "a write lane asks for write access");
            let folder = Folder::attach_writer(peer, &Route::lane(index), trust, share)
                .expect("the write lane's folder attaches");
            let mut credential = if index == 0 {
                Credential::rdma(trust, share, b"Test")
            } else {
                Credential::lane(trust, share, index)
            };
            credential.folder = Some(folder.clone());
            let sent = sent.clone();
            let server: Server = Box::new(move |mut stream: UnixStream| {
                let lane = Lane::writer(index, count);
                admit_writer(&mut stream, trust, share, lane, &folder, FIRST + 2);
                sent.send((index, stream, folder)).unwrap();
            });
            Some((credential, Some(server)))
        });
        self.primary
            .admit_writers(&sockets)
            .expect("the write lanes are admitted");
        let mut admitted: Vec<(u8, UnixStream, Folder)> =
            (0..count).map(|_| received(&served)).collect();
        admitted.sort_by_key(|(index, ..)| *index);
        spy.respond(|_| None);
        self.writers = Reader::admitted(count as usize);
        for (member, (_, stream, folder)) in admitted.into_iter().enumerate() {
            assert_eq!(folder.region().link, self.folders[member].region().link);
            self.writer_peers.push(stream);
            self.writer_folders.push(folder);
        }
        for endpoint in self.endpoints() {
            endpoint.attach_writer(FIRST + 2);
        }
    }
    /// The made-up device of every member's link, the primary's first.
    pub(crate) fn endpoints(&self) -> Vec<&'static Endpoint> {
        self.folders.iter().map(device).collect()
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
    /// Waits until no member's stream has work in flight and every READ's
    /// closing ACK arrived.
    pub(crate) fn settle(&self) {
        settle(&self.members(), &self.endpoints());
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
    /// Checks what the family leaves once its primary was invalidated:
    /// every member's control channel closed, and nothing of the Agent's,
    /// each member's folder let go and its link's queue pair destroyed.
    pub(crate) fn assert_released(&self) {
        self.control.assert_closed();
        for control in &self.lane_controls {
            control.assert_closed();
        }
        for (peer, folder) in self.writer_peers.iter().zip(&self.writer_folders) {
            assert_peer_closed(peer);
            folder.assert_released();
        }
        for folder in &self.folders {
            released(folder);
        }
    }
}

/// A producer can fail while a metadata operation or a parallel write waits
/// to drain it. The drain keeps that failure and refuses the operation
/// before anything is sent on any lane's channel, whose session is then
/// ended and reported once. The failure can also come before the operation
/// starts, when it must not be cleared or answered with a second request.
/// The producer's failure is its next READ, which the server refuses once
/// the case lets its answer through.
pub(crate) fn background_failure_during_drain() {
    let resume_polls = hold_polls();
    for mode in 0..3 {
        let parallel = mode == 1;
        let options = Options::rdma(true);
        let family = if parallel {
            Family::new(options, 2, file(256 * MIB))
        } else {
            Family::of(rdma_session(options, file(256 * MIB)))
        };
        let reader = &family.primary;
        assert_eq!(reader.open(b"/file", true).handle, 123);
        // Dense forward reads establish read-ahead. The producer is the
        // family's last member: a read of its next MiB, its read-ahead
        // settled, then a read of the MiB after, which that read-ahead holds
        // and whose next speculative READ's answer is held.
        family.read_forward(0, 64 * MIB);
        let producer = family.lanes.last().unwrap_or(reader);
        let endpoint = *family.endpoints().last().unwrap();
        let next = if parallel { 17 * STRIPE } else { 64 * MIB };
        family.read_forward(next, next + MIB);
        family.settle();
        endpoint.refuse_next(libc::EIO as u32, Damage::None);
        let hold = endpoint.hold_read(None);
        family.read_forward(next + MIB, next + 2 * MIB);
        assert!(hold.entered.wait(), "the producer asked its next READ");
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
                assert!(JOINED.wait(), "the operation reached the producer's join");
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
        // nothing but doorbells, and no lane's link carried a WRITE.
        for endpoint in family.endpoints() {
            assert_eq!(endpoint.writes(), (0, 0));
        }
        family.assert_released();
        reader.invalidate();
        assert_eq!(polls(&reader.queue(RESUME_QUEUE)), (1, 0), "mode {mode}");
    }
    drop(resume_polls);
}

/// A stream job holds the native owner from its submission through its
/// return: with the case's last reference gone, the owner lives until the
/// stream, whose READ's answer is held, returns, and its final release then
/// destroys the reader on the stream's own executor. Being on some reader's
/// executor never skips the join of another reader's: a metadata operation
/// submitted to one reader's stream queue waits for the other's stream,
/// whose failure then ends it before its request is sent.
pub(crate) fn worker_owner_lifetime_and_cross_lane_join() {
    let resume_polls = hold_polls();
    // A session whose stream has asked its next READ, which the server
    // refuses once the case lets its answer through.
    let held_session = |options: Options| {
        let session = rdma_session(options, file(66 * protocol::TLRangePayloadBytes as u64));
        let reader = &session.reader;
        assert_eq!(reader.open(b"/file", false).handle, 123);
        crate::transport::prime(reader, session.endpoint, 123);
        session.endpoint.refuse_next(libc::EIO as u32, Damage::None);
        let hold = session.endpoint.hold_read(None);
        crate::transport::start_read_ahead(reader, 123);
        assert!(hold.entered.wait(), "the stream asked its next READ");
        (session, hold)
    };
    let (session, hold) = held_session(Options::rdma(false));
    let Session {
        reader,
        control,
        folder,
        ..
    } = session;
    let weak = reader.weak();
    let deallocated = DEALLOCATED.load(Ordering::SeqCst);
    drop(reader);
    // Only the stream job's retain keeps the owner.
    assert!(weak.alive());
    assert_eq!(DEALLOCATED.load(Ordering::SeqCst), deallocated);
    hold.release.signal();
    assert!(eventually(|| !weak.alive()));
    assert!(eventually(
        || DEALLOCATED.load(Ordering::SeqCst) == deallocated + 1
    ));
    control.assert_closed();
    released(&folder);

    let other = rdma_session(
        Options::rdma(false),
        file(66 * protocol::TLRangePayloadBytes as u64),
    );
    let options = Options::rdma(false);
    let (session, hold) = held_session(options);
    let spy = install(Spy::new(options.connection));
    let reader = Arc::new(session.reader);
    let (sent, answers) = mpsc::channel();
    JOIN_QUEUE.store(reader.queue(STREAM_QUEUE).0, Ordering::SeqCst);
    {
        let reader = Arc::clone(&reader);
        other.reader.queue(STREAM_QUEUE).submit(move || {
            sent.send(reader.stat(b"").failure).unwrap();
        });
    }
    assert!(JOINED.wait(), "the operation joins the other executor");
    // The join waits behind the held READ on that executor, so nothing is
    // answered until the case releases it.
    assert_eq!(
        answers.try_recv().err(),
        Some(mpsc::TryRecvError::Empty),
        "the operation waits at the join"
    );
    hold.release.signal();
    let failure = received(&answers);
    // The joined producer's failure ends the lookup before it is sent.
    assert_eq!(failure.map(|(code, _)| code), Some(libc::EIO));
    assert!(reader.failed());
    assert_eq!((spy.terminal(), spy.credentials()), (1, 0));
    session.control.assert_closed();
    released(&session.folder);
    reader.invalidate();
    assert_eq!(
        polls(&reader.queue(RESUME_QUEUE)),
        (1, 0),
        "the failure's resume poll is held"
    );
    other.finish();
    drop(resume_polls);
}

/// The primary owns its lanes: invalidating it stops every lane's worker
/// and cancels every lane's channel before it joins any lane, each lane's
/// transport is let go once, and the lanes go with the family. Cleanup
/// joins the first lane's executor first, which a held job occupies. While
/// it waits there, every lane's channel has ended, and the second lane's
/// worker is stopped: its stream, which had asked a READ whose answer the
/// server holds, returns without it, and the answer the server sends then
/// is published nowhere and asks the server for nothing more. Once cleanup
/// returns, the Agent lets each lane's folder go and destroys its link's
/// queue pair, once.
pub(crate) fn reader_owns_lane_membership() {
    let family = Family::new(Options::rdma(false), 3, file(256 * MIB));
    let reader = &family.primary;
    assert_eq!(reader.open(b"/file", false).handle, 123);
    family.read_forward(0, 64 * MIB);
    // Stripe 17 belongs to the second lane, at 20 MiB of it: a demand read
    // there fetches that MiB, then the MiB after it ahead, whose delivery
    // is held.
    let endpoints = family.endpoints();
    let hold = endpoints[2].hold_read(Some(21 * MIB));
    family.read_forward(17 * STRIPE, 17 * STRIPE + MIB);
    assert!(hold.entered.wait(), "the second lane reads ahead");
    let reads = endpoints[2].reads().0;
    let weak: Vec<_> = family.lanes.iter().map(Reader::weak).collect();
    let first_queue = family.lanes[0].queue(STREAM_QUEUE);
    let second_queue = family.lanes[1].queue(STREAM_QUEUE);
    let Family {
        primary,
        control,
        lanes,
        lane_controls,
        folders,
        ..
    } = family;
    drop(lanes);
    let held = hold_queue(&first_queue);
    JOIN_QUEUE.store(first_queue.0, Ordering::SeqCst);
    let primary = Arc::new(primary);
    let invalidating = {
        let primary = Arc::clone(&primary);
        thread::spawn(move || primary.invalidate())
    };
    assert!(JOINED.wait(), "cleanup joins the first lane's executor");
    // Every lane's channel ended before the first join: each lane's server
    // reads its end, past the doorbells the lane rang before, while the
    // held job keeps the cleanup.
    for control in &lane_controls {
        assert!(
            eventually(|| control.reached_end()),
            "every lane's channel was cancelled"
        );
    }
    // And every lane's worker was stopped: the second lane's stream returns
    // with its READ unanswered.
    let returned = Arc::new(Signal::new());
    {
        let returned = Arc::clone(&returned);
        second_queue.submit(move || returned.signal());
    }
    assert!(returned.wait(), "the second lane's stream returned");
    assert!(!invalidating.is_finished());
    // The answer it no longer waits for is published nowhere, and the lane
    // asks for nothing after it.
    hold.release.signal();
    held.signal();
    invalidating.join().unwrap();
    control.assert_closed();
    for control in &lane_controls {
        control.assert_closed();
    }
    for folder in &folders {
        released(folder);
    }
    assert_eq!(
        endpoints[2].reads().0,
        reads,
        "a stopped stream asks nothing"
    );
    // The family released its lanes.
    for lane in &weak {
        assert!(eventually(|| !lane.alive()));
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
                assert!(done.wait(), "the backward miss finishes");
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
            family.assert_released();
        }
    }
}
