//! An RDMA lane's attachment to the Agent's link and its cells through its
//! port (cells/port.rs), end to end through the core's C interface, with
//! this binary as both of the lane's other parties (agent.rs, peer.rs,
//! verbs.rs).
//!
//! The cases: reads through the port, with a damaged cell the Agent asks
//! for again; a write of two windows, one the server refuses, and reads
//! around them; a striped session whose lanes attach to a link each, and
//! the loss of one of them; the loss of a lane's link, by its queue pair's
//! error and by the Agent's detach, each failing the session as transport
//! loss, and the resumes that attach again on a new link, a session's
//! write lane with its read lane; a server that no longer has the link; and handshakes whose region cannot be mapped, is
//! never bound, is let go or is failed, or whose answers are not those of a
//! lane on the link its credential named. Each case ends with nothing of
//! the Agent's left: no region's name, no link up, and every link's queue
//! pair destroyed.
use crate::{
    agent::{Folder, Peer, Route, retire_link, stale_config},
    big_endian::{put_u32, put_u64, u64_at},
    broker::{Credential, Server, Spy, broker, install},
    core::{Options, Reader, Region},
    hooks::{
        JUMP_AFTER_SEND, JUMPED, JUMPED_WAITS, JUMPS, POLL_PACE, RESUME_QUEUE, hold_raw_clock,
        poll_pace, release_raw_clock,
    },
    peer::{
        Attach, Control, FIRST, File, Lane, PAST_LANE_LOSS_SETTLE, admit, admit_writer,
        advance_between_polls, assert_peer_closed, attach, config, device, eventually, hold_queue,
        rdma_session as session, read_pattern as read, received, released, serve_attach,
        serve_metadata, settle,
    },
    tcp::pattern,
    verbs::Final,
};
use rotorfs_core::{cell, protocol};
use std::{
    io::{Read, Write},
    os::{
        fd::{AsRawFd, IntoRawFd},
        unix::net::UnixStream,
    },
    sync::{
        Arc,
        atomic::{AtomicU32, Ordering},
        mpsc,
    },
    thread,
};

const MIB: u64 = 1 << 20;
const PAYLOAD: u64 = protocol::TLRangePayloadBytes as u64;
const STRIPE: u64 = protocol::TLShareReadStripeBytes as u64;
const RESUMED: u64 = rotorfs_core::broker::TLConnectionBrokerResumeOutcomeResumed as u64;
/// A primary's lane with read access, alone in its session.
const READING: Lane = Lane {
    writable: false,
    ..Lane::PRIMARY
};

/// The file the cases read and write, behind handle 123.
fn files(size: u64) -> Vec<File> {
    vec![File {
        path: b"/file",
        handle: 123,
        size,
    }]
}
/// A lane that attached reads through its port: its READs travel on the
/// Agent's link, on the channel the server's config named, and the bytes
/// are the file's. The Agent asks again for a pass with a damaged cell,
/// from the first cell of that cell's bank, and the reader sees only the
/// bytes: the range is one READ, read again from the cache with no
/// request. A read of one payload is a REQUEST and its closing ACK.
pub(crate) fn attached_lane_reads_through_its_port() {
    for (offset, length, sequence, failures) in [
        (37, 20 * MIB + 17, 100, 1),
        (0, 24 * MIB, 191, 2),
        (53, 3 * MIB + 41, u64::MAX, 0),
    ] {
        let options = Options::rdma(false);
        let session = session(options, files(offset + length + PAYLOAD));
        let spy = install(Spy::new(options.connection));
        let (reader, endpoint) = (&session.reader, session.endpoint);
        endpoint.serve_pattern(1, 0);
        assert_eq!(reader.open(b"/file", false).handle, 123);
        endpoint.corrupt(1, sequence, failures);
        read(reader, 123, offset, length);
        settle(&[reader], &[endpoint]);
        assert_eq!(endpoint.reads(), (1, failures), "cell {sequence}");
        read(reader, 123, offset + 7, (length - 7).min(3 * MIB + 41));
        settle(&[reader], &[endpoint]);
        assert_eq!(endpoint.reads().0, 1, "the cache served the read again");
        // The file's last payload, which nothing read ahead: one REQUEST
        // and its closing ACK.
        let controls = endpoint.controls();
        read(reader, 123, offset + length, PAYLOAD);
        settle(&[reader], &[endpoint]);
        assert_eq!(endpoint.reads().0, 2);
        assert_eq!(endpoint.controls() - controls, 2);
        assert_eq!((spy.terminal(), spy.credentials()), (0, 0));
        session.finish();
    }
}

/// A write's FINAL for `write`: its status, and for a success the file's
/// attributes after `transferred` bytes made it `size` bytes long.
fn last(write: &crate::verbs::Write, status: i32, transferred: u64, size: u64) -> Final {
    let mut answer = [0u8; size_of::<protocol::TLShareResponseWire>()];
    put_u32(&mut answer, 0, protocol::TLShareResponseMagic as u32);
    put_u32(&mut answer, 4, protocol::TLShareProtocolVersion as u32);
    put_u32(&mut answer, 8, status as u32);
    put_u64(&mut answer, 16, write.request);
    put_u64(&mut answer, 32, 3);
    if status == 0 {
        put_u32(&mut answer, 12, protocol::TLShareItemTypeFile as u32);
        put_u64(&mut answer, 24, write.handle);
        put_u64(&mut answer, 40, transferred);
        put_u64(&mut answer, 48, size);
        put_u64(&mut answer, 56, size.next_multiple_of(4096));
    }
    Final {
        refused: status != 0,
        response: answer,
    }
}

/// A lane that attached writes through its port: the extension feeds the
/// write's cells to the Agent, which sends a window, waits for the server's
/// ACK and sends the rest, and the write returns the server's FINAL. A
/// write the server refuses, which it does in answer to the write's first
/// window, keeps the session, and the lane's reads and its next write go
/// on through the same port, whose slots all came back.
pub(crate) fn attached_lane_writes_through_its_port() {
    let options = Options::rdma(true);
    // More than a window of data cells: an ACK, then the rest.
    let length = 13 * MIB + 5;
    let size = 7 + length;
    let session = session(options, files(size));
    let spy = install(Spy::new(options.connection));
    let (reader, endpoint) = (&session.reader, session.endpoint);
    endpoint.serve_pattern(1, 0);
    assert_eq!(reader.open(b"/file", true).handle, 123);
    let mut payload = vec![0u8; length as usize];
    pattern(123, 7, &mut payload);
    // A write of one window, which the server refuses the first time.
    let short = 2 * PAYLOAD;
    let refusals = Arc::new(AtomicU32::new(0));
    {
        let (refusals, expected) = (Arc::clone(&refusals), payload.clone());
        endpoint.answer_writes(move |write, extents, sent, data| {
            let length = write.length;
            assert!(write.handle == 123 && (length == short || length == expected.len() as u64));
            assert_eq!(extents, &[protocol::WriteExtent { offset: 7, length }][..]);
            // The table's cell and the data's, all of them.
            assert_eq!(sent, 1 + cell::cells(length));
            assert!(
                data == &expected[..length as usize],
                "the bytes the reader wrote"
            );
            if length == short && refusals.fetch_add(1, Ordering::SeqCst) == 0 {
                return last(write, libc::EACCES, 0, 0);
            }
            last(write, 0, length, size)
        });
    }
    let cells = 1 + cell::cells(length) as u32;
    let short_cells = 1 + cell::cells(short) as u32;
    // A read first: its banks' slots go back to the pool before the write.
    read(reader, 123, 0, PAYLOAD);
    let (head, tail) = payload.split_at(5 * MIB as usize + 3);
    let written = reader.write(123, 7, &[head, tail], 4096);
    assert!(written.success && written.error.is_none());
    assert_eq!(written.written, Some(length as usize));
    let attributes = written.attributes.expect("the write's attributes");
    assert_eq!(u64_at(&attributes, 48), size);
    assert_eq!(endpoint.writes(), (1, cells));
    // The lane reads on, on the pool the write gave its slots back to.
    read(reader, 123, 5 * MIB, 2 * PAYLOAD);
    let refused = reader.write(123, 7, &[&payload[..short as usize]], 4096);
    assert!(!refused.success);
    assert_eq!(refused.error.map(|(code, _)| code), Some(libc::EACCES));
    assert!(!reader.failed() && spy.terminal() == 0);
    assert_eq!(endpoint.writes(), (2, cells + short_cells));
    let again = reader.write(123, 7, &[&payload[..short as usize]], 4096);
    assert!(again.success && again.written == Some(short as usize));
    assert_eq!(endpoint.writes(), (3, cells + 2 * short_cells));
    let whole = reader.write(123, 7, &[&payload], 4096);
    assert!(whole.success && whole.written == Some(length as usize));
    assert_eq!(endpoint.writes(), (4, 2 * cells + 2 * short_cells));
    read(reader, 123, size - PAYLOAD, PAYLOAD);
    assert_eq!((spy.terminal(), spy.credentials()), (0, 0));
    session.finish();
}

/// A striped session whose lanes attach: each lane's credential names a
/// region of its own and the link over its own route, so the session has a
/// link for each cable, and a striped read assembles the file from the
/// lanes' ports. The loss of one lane's link, here its queue pair's error,
/// fails the session as transport loss: nothing is reported as terminal,
/// and the session asks for its resume at the pace of a lost lane while the
/// loss may still be told apart, then at the ordinary pace, since no
/// device's peer interface ended: the link watcher noted nothing. The case
/// holds the raw clock from before the loss, and moves it past the settle.
pub(crate) fn attached_stripe_uses_a_link_for_each_lane() {
    let mut options = Options::rdma(false);
    options.lanes = 2;
    let (trust, share) = (options.trust, options.share);
    let size = 8 * STRIPE;
    let primary = session(options, files(size));
    let peer = primary.peer;
    let reader = &primary.reader;
    let lane = |index| Lane::of(index, 2, false);
    let spy = install(Spy::new(options.connection));
    let (sent, served) = mpsc::channel();
    spy.respond(move |ask| {
        let index: u8 = ask.socket["LANE0".len()..].parse().expect("a lane socket");
        // The Agent attaches the lane before it hands over the credential.
        let folder = attach(peer, trust, share, &Route::lane(index));
        let mut credential = Credential::lane(trust, share, index);
        credential.writable = false;
        credential.folder = Some(folder.clone());
        let sent = sent.clone();
        let server: Server = Box::new(move |mut stream: UnixStream| {
            admit(&mut stream, trust, share, lane(index), &folder);
            sent.send((Control::doorbells(stream), folder)).unwrap();
        });
        Some((credential, Some(server)))
    });
    reader
        .admit(&[broker().socket("LANE01")])
        .expect("the lane is admitted");
    let (lane_control, lane_folder) = received(&served);
    spy.respond(|_| None);
    let lanes = Reader::admitted(1);
    assert_eq!(lanes[0].device_name(), b"rdma_en8");
    // A link for each lane: two routes, two IDs, two queue pairs.
    let endpoints = [primary.endpoint, device(&lane_folder)];
    assert_ne!(primary.folder.region().link, lane_folder.region().link);
    assert!(peer.linked(&Route::lane(0)) && peer.linked(&Route::lane(1)));
    for (index, endpoint) in endpoints.iter().enumerate() {
        endpoint.serve_files(&files(size), 2, index as u32);
        endpoint.serve_pattern(2, index as u32);
    }
    assert_eq!(reader.open(b"/file", false).handle, 123);
    read(reader, 123, STRIPE - 19, 2 * STRIPE + 53);
    read(reader, 123, 7, 41);
    settle(&[reader, &lanes[0]], &endpoints);
    assert!(endpoints.iter().all(|endpoint| endpoint.reads().0 >= 1));
    assert!(!reader.failed() && !lanes[0].failed());
    // The second lane's link is lost: its queue pair's polls fail, the
    // Agent retires the link, and the lane's region reads lost.
    hold_raw_clock();
    endpoints[1].fail_polls();
    assert!(
        eventually(|| !peer.linked(&Route::lane(1))),
        "the Agent retired the lane's link"
    );
    assert!(peer.linked(&Route::lane(0)), "the primary's link is up");
    POLL_PACE.store(0, Ordering::SeqCst);
    // Lane one's stripe, which nothing read.
    let mut byte = [0xa5u8];
    let failed = reader.read_into(123, 5 * STRIPE, &mut byte).err();
    assert_eq!(failed.map(|(code, _)| code), Some(libc::EIO));
    assert!(reader.failed());
    assert_eq!(spy.terminal(), 0, "a lost lane is no terminal end");
    assert!(
        eventually(|| poll_pace() == 100),
        "the pace of a lane that may be lost"
    );
    advance_between_polls(&reader.queue(RESUME_QUEUE), PAST_LANE_LOSS_SETTLE);
    assert!(eventually(|| poll_pace() == 2000), "the ordinary pace");
    release_raw_clock();
    assert_eq!(spy.terminal(), 0);
    reader.quiesce();
    primary.control.assert_closed();
    lane_control.assert_closed();
    drop(lanes);
    released(&primary.folder);
    released(&lane_folder);
    assert!(!peer.linked(&Route::lane(0)) && !peer.linked(&Route::lane(1)));
}

/// What a resume's share server hands the case: the folder the Agent
/// attached for the resumed lane, and the lane's control channel's server.
type Resumed = (Folder, Control);
/// Answers each resume of `options`' session with a credential whose lane
/// attaches a new folder, and each metadata sibling with one that shares no
/// region: the Agent attaches the folder, on a link it makes when the one
/// before is gone, and the share server serves `size` bytes of the file's
/// pattern on that link. The case gets each resumed lane, and each
/// sibling's channel, which the server holds until the case lets it go.
fn resume_attached(
    spy: &Spy,
    options: Options,
    peer: Peer,
    size: u64,
) -> (mpsc::Receiver<Resumed>, mpsc::Receiver<UnixStream>) {
    let (trust, share) = (options.trust, options.share);
    let metadata = broker().socket("METADA");
    let (sent, served) = mpsc::channel();
    let (sibling_sent, siblings) = mpsc::channel();
    spy.respond(move |ask| match ask.socket.as_str() {
        "METADA" => {
            let sent = sibling_sent.clone();
            let server: Server = Box::new(move |mut stream: UnixStream| {
                serve_metadata(&mut stream, trust, share, options.write, 0, 0);
                let _ = sent.send(stream);
            });
            let mut credential = Credential::rdma(trust, share, b"Test");
            credential.writable = options.write;
            Some((credential, Some(server)))
        }
        _ => {
            let folder = attach(peer, trust, share, &Route::lane(0));
            let endpoint = device(&folder);
            endpoint.serve_files(&files(size), 1, 0);
            endpoint.serve_pattern(1, 0);
            let mut credential = Credential::rdma(trust, share, b"Test");
            credential.writable = options.write;
            credential.metadata = metadata.clone();
            credential.folder = Some(folder.clone());
            let sent = sent.clone();
            let server: Server = Box::new(move |mut stream: UnixStream| {
                let lane = Lane {
                    writable: options.write,
                    ..Lane::PRIMARY
                };
                admit(&mut stream, trust, share, lane, &folder);
                let _ = sent.send((folder, Control::serve(stream, files(size))));
            });
            Some((credential, Some(server)))
        }
    });
    (served, siblings)
}

/// The loss of a lane's link fails its session as transport loss, and the
/// session's resume attaches again. The link is lost first by its queue
/// pair's error: the Agent retires the link and the lane's region reads
/// lost. Then the Agent lets the resumed folder go, as it does when it
/// gives a lane up, and that region reads detached. Each time an idle lane
/// learns nothing, the next read fails with nothing posted for it, nothing
/// is reported as terminal, and the session, which runs over one link, asks
/// for its resume at the ordinary pace. The resume's credential names a new
/// region on a new link, since the link before went with its last folder,
/// and a metadata sibling, which the resumed session attaches; the session
/// reads through the new port.
pub(crate) fn attached_lane_loss_resumes_on_a_new_link() {
    let options = Options::rdma(false);
    let size = 66 * PAYLOAD;
    let route = Route::lane(0);
    let first = session(options, files(size));
    let (peer, reader) = (first.peer, &first.reader);
    first.endpoint.serve_pattern(1, 0);
    let spy = install(Spy::new(options.connection));
    let (served, siblings) = resume_attached(&spy, options, peer, size);
    assert_eq!(reader.open(b"/file", false).handle, 123);
    read(reader, 123, 0, PAYLOAD);
    settle(&[reader], &[first.endpoint]);

    // The queue pair's error.
    let resume = hold_queue(&reader.queue(RESUME_QUEUE));
    POLL_PACE.store(0, Ordering::SeqCst);
    first.endpoint.fail_polls();
    assert!(
        eventually(|| !peer.linked(&route)),
        "the Agent retired the link"
    );
    assert!(!reader.failed(), "an idle lane learns nothing");
    let requests = first.endpoint.requests();
    let failed = reader.read(123, 32 * PAYLOAD, PAYLOAD as usize).err();
    assert_eq!(failed.map(|(code, _)| code), Some(libc::EIO));
    assert!(reader.failed());
    assert_eq!(spy.terminal(), 0, "a lost link is no terminal end");
    assert_eq!(first.endpoint.requests(), requests, "nothing was posted");
    // The failing read scheduled the one poll the held queue lets it, at
    // the ordinary pace of two seconds, not a lost lane's tenth of one.
    assert_eq!(
        poll_pace(),
        2000,
        "a session over one link asks for its resume at the ordinary pace"
    );
    first.control.assert_closed();
    released(&first.folder);
    resume.signal();
    assert!(eventually(|| !reader.failed()), "the session resumed");
    let (second, second_control) = received(&served);
    // The resume's outcome is reported once the rebind returned.
    assert!(eventually(|| spy.outcome(RESUMED) == 1));
    assert_ne!(second.region().link, first.folder.region().link);
    assert!(!std::ptr::eq(device(&second), first.endpoint));
    assert!(peer.linked(&route) && !second.named());
    assert_eq!(reader.open(b"/file", false).handle, 123);
    read(reader, 123, 32 * PAYLOAD, PAYLOAD);
    settle(&[reader], &[device(&second)]);
    assert_eq!(device(&second).reads().0, 1);

    // The Agent lets the folder go.
    let resume = hold_queue(&reader.queue(RESUME_QUEUE));
    assert!(second.detach());
    assert!(
        eventually(|| !peer.linked(&route)),
        "the link went with its last folder"
    );
    let failed = reader.read(123, 7 * PAYLOAD, PAYLOAD as usize).err();
    assert_eq!(failed.map(|(code, _)| code), Some(libc::EIO));
    assert!(reader.failed());
    assert_eq!(
        spy.terminal(),
        0,
        "a lane the Agent let go is no terminal end"
    );
    second_control.assert_closed();
    released(&second);
    resume.signal();
    assert!(eventually(|| !reader.failed()), "the session resumed");
    let (third, third_control) = received(&served);
    assert!(eventually(|| spy.outcome(RESUMED) == 2));
    assert_ne!(third.region().link, second.region().link);
    assert_eq!(reader.open(b"/file", false).handle, 123);
    read(reader, 123, 7 * PAYLOAD, PAYLOAD);
    settle(&[reader], &[device(&third)]);
    assert_eq!(spy.terminal(), 0);

    spy.respond(|_| None);
    reader.quiesce();
    third_control.assert_closed();
    released(&third);
    assert!(!peer.linked(&route), "no link is left");
    // Each resume attached its sibling, and the session let each one go.
    let siblings: Vec<UnixStream> = siblings.try_iter().collect();
    assert_eq!(siblings.len(), 2);
    for sibling in &siblings {
        assert_peer_closed(sibling);
    }
}

/// A session that writes has a write lane on its read lane's link, which
/// brings the link no extent. The loss of the link fails the session as
/// transport loss and ends both lanes. The resume's credential lists the
/// write lane again, and the resumed session admits it beside its read
/// lane, on the link the resume made. Nothing is left of either write lane
/// once its session let it go.
pub(crate) fn resumed_session_admits_its_write_lane_again() {
    let options = Options::rdma(true);
    let (trust, share) = (options.trust, options.share);
    let size = 66 * PAYLOAD;
    let route = Route::lane(0);
    let first = session(options, files(size));
    let (peer, reader) = (first.peer, &first.reader);
    first.endpoint.serve_pattern(1, 0);
    let spy = install(Spy::new(options.connection));
    let writer = broker().socket("WRITE0");
    let metadata = broker().socket("METADA");
    let (lane_sent, lanes) = mpsc::channel();
    let (sibling_sent, siblings) = mpsc::channel();
    let (sent, served) = mpsc::channel();
    spy.respond({
        let writer = writer.clone();
        move |ask| {
            let mut credential = Credential::rdma(trust, share, b"Test");
            let server: Server = if ask.socket == "METADA" {
                let sent = sibling_sent.clone();
                Box::new(move |mut stream: UnixStream| {
                    serve_metadata(&mut stream, trust, share, true, 0, 0);
                    let _ = sent.send(stream);
                })
            } else if ask.socket == "WRITE0" {
                assert!(ask.write, "a write lane asks for write access");
                let folder = Folder::attach_writer(peer, &Route::lane(0), trust, share)
                    .expect("the write lane's folder attaches");
                credential.folder = Some(folder.clone());
                let sent = lane_sent.clone();
                Box::new(move |mut stream: UnixStream| {
                    let lane = Lane::writer(0, 1);
                    admit_writer(&mut stream, trust, share, lane, &folder, FIRST + 2);
                    let _ = sent.send((folder, stream));
                })
            } else {
                let folder = attach(peer, trust, share, &Route::lane(0));
                let endpoint = device(&folder);
                endpoint.serve_files(&files(size), 1, 0);
                endpoint.serve_pattern(1, 0);
                credential.writers = vec![writer.clone()];
                credential.metadata.clone_from(&metadata);
                credential.folder = Some(folder.clone());
                let sent = sent.clone();
                Box::new(move |mut stream: UnixStream| {
                    admit(&mut stream, trust, share, Lane::PRIMARY, &folder);
                    let _ = sent.send((folder, Control::serve(stream, files(size))));
                })
            };
            Some((credential, Some(server)))
        }
    });
    let extents = |endpoint: &crate::verbs::Endpoint| endpoint.trace().matches('M').count();
    let alone = extents(first.endpoint);
    reader
        .admit_writers(&[writer])
        .expect("the write lane is admitted");
    let (first_writer, first_lane) = received(&lanes);
    assert_eq!(first_writer.region().link, first.folder.region().link);
    assert_eq!(reader.open(b"/file", false).handle, 123);
    read(reader, 123, 0, PAYLOAD);
    settle(&[reader], &[first.endpoint]);
    assert_eq!(
        extents(first.endpoint),
        alone,
        "a write lane brings no extent"
    );

    let resume = hold_queue(&reader.queue(RESUME_QUEUE));
    first.endpoint.fail_polls();
    assert!(
        eventually(|| !peer.linked(&route)),
        "the Agent retired the link"
    );
    let failed = reader.read(123, 32 * PAYLOAD, PAYLOAD as usize).err();
    assert_eq!(failed.map(|(code, _)| code), Some(libc::EIO));
    assert!(reader.failed());
    assert_eq!(spy.terminal(), 0, "a lost link is no terminal end");
    first.control.assert_closed();
    assert_peer_closed(&first_lane);
    first_writer.assert_released();
    released(&first.folder);
    resume.signal();
    assert!(eventually(|| !reader.failed()), "the session resumed");
    let (second, second_control) = received(&served);
    let (second_writer, second_lane) = received(&lanes);
    assert!(eventually(|| spy.outcome(RESUMED) == 1));
    assert_ne!(second.region().link, first.folder.region().link);
    assert_eq!(second_writer.region().link, second.region().link);
    assert!(second_writer.endpoint().is_none() && !second_writer.named());
    assert_eq!(reader.open(b"/file", false).handle, 123);
    read(reader, 123, 32 * PAYLOAD, PAYLOAD);
    settle(&[reader], &[device(&second)]);
    assert_eq!(spy.terminal(), 0);

    spy.respond(|_| None);
    reader.quiesce();
    second_control.assert_closed();
    assert_peer_closed(&second_lane);
    second_writer.assert_released();
    released(&second);
    assert!(!peer.linked(&route), "no link is left");
    // The resume attached its metadata sibling, and the session let it go.
    let siblings: Vec<UnixStream> = siblings.try_iter().collect();
    assert_eq!(siblings.len(), 1);
    assert_peer_closed(&siblings[0]);
}

/// A server that no longer has the link answers the attaching hello with
/// ESTALE. The lane's handshake fails with it, and the Agent, which sees
/// the same config pass its relay, retires the link, so the next attach
/// makes a new one. A config the Agent cannot bind fails the handshake
/// with the Agent's errno and leaves the link up. After both, a lane
/// attaches to a link made anew.
pub(crate) fn stale_link_refuses_the_attach() {
    let mut options = Options::rdma(false);
    let (trust, share) = (options.trust, options.share);
    let peer = Peer::new();
    let route = Route::lane(0);
    let folder = attach(peer, trust, share, &route);
    let endpoint = device(&folder);
    options.route.region = folder.region();
    let (client, local) = UnixStream::pair().unwrap();
    let mut remote = folder.relay(local);
    let server = {
        let link = folder.region().link;
        thread::spawn(move || {
            let stale = Lane {
                status: libc::ESTALE as u32,
                ..READING
            };
            let answer = Attach::on(link, FIRST);
            serve_attach(&mut remote, trust, share, stale, answer, || {});
            assert_peer_closed(&remote);
        })
    };
    let failure = Reader::connect(options, client.into_raw_fd()).err();
    assert_eq!(
        failure,
        Some((libc::ESTALE, "share authentication failed".to_owned()))
    );
    server.join().unwrap();
    assert!(
        eventually(|| !peer.linked(&route)),
        "the Agent retired the link"
    );
    released(&folder);
    assert_eq!(endpoint.controls(), 0, "the link carried no cell");
    // A config whose channel the Agent cannot open: a number of the parity
    // the Agent's own end draws, which the server never drew. The Agent
    // binds nothing and ends the lane's channel before Accepted, and the
    // handshake fails with what the Agent said of the region. The link is
    // no worse for it.
    let unbound = attach(peer, trust, share, &route);
    assert!(!std::ptr::eq(device(&unbound), endpoint), "a new link");
    options.route.region = unbound.region();
    let (client, local) = UnixStream::pair().unwrap();
    let mut remote = unbound.relay(local);
    let server = {
        let link = unbound.region().link;
        thread::spawn(move || {
            let answer = Attach::on(link, FIRST + 1);
            serve_attach(&mut remote, trust, share, READING, answer, || {});
            assert_peer_closed(&remote);
        })
    };
    let failure = Reader::connect(options, client.into_raw_fd()).err();
    assert_eq!(
        failure,
        Some((
            libc::EINVAL,
            "shared lane region was not attached".to_owned()
        ))
    );
    server.join().unwrap();
    unbound.assert_released();
    assert!(peer.linked(&route), "the link stays up");
    retire_link(peer, &route, trust, share);
    released(&unbound);
    // The next attach makes a link again.
    options.route.region = Region::NONE;
    let again = session(options, files(PAYLOAD));
    assert!(!std::ptr::eq(again.endpoint, endpoint));
    assert_ne!(again.folder.region().link, folder.region().link);
    again.finish();
}

/// One handshake of a lane whose route names `region`, over a channel no
/// relay binds: `serve` is the share server's side, and the result is the
/// handshake's failure.
fn refused(
    options: Options,
    region: Region,
    serve: impl FnOnce(UnixStream) + Send + 'static,
) -> (i32, String) {
    let mut options = options;
    options.route.region = region;
    let (client, peer) = UnixStream::pair().unwrap();
    let server = thread::spawn(move || serve(peer));
    let failure = Reader::connect(options, client.into_raw_fd())
        .err()
        .expect("the handshake fails");
    server.join().unwrap();
    failure
}

/// An RDMA lane's handshake fails, with nothing started, when its region
/// cannot be mapped, when the server's answers are not those of a lane on
/// the link its credential named, and when the Agent does not bind the
/// lane's channel. The config names that link, a channel, and the cell's
/// length and receive depth, not those of TCP's frames. A region that stays
/// pending fails the handshake at its deadline, one the Agent failed with
/// its errno, and one the Agent let go with EIO.
pub(crate) fn attach_that_is_not_bound_fails_the_handshake() {
    let options = Options::rdma(false);
    let (trust, share) = (options.trust, options.share);
    let peer = Peer::new();
    let route = Route::lane(0);
    let folder = attach(peer, trust, share, &route);
    let endpoint = device(&folder);
    let region = folder.region();
    let unsafe_config = (libc::EPROTO, "unsafe share-server configuration".to_owned());
    let unattached = |code| (code, "shared lane region was not attached".to_owned());
    let answered = move |answer: Attach, reached: Box<dyn FnOnce() + Send>| {
        move |mut stream: UnixStream| {
            serve_attach(&mut stream, trust, share, READING, answer, reached);
            assert_peer_closed(&stream);
        }
    };
    let idle = || -> Box<dyn FnOnce() + Send> { Box::new(|| {}) };

    // No shared memory object has the name: no hello is sent.
    let mut missing = region;
    missing.name[..8].copy_from_slice(b"rfs.none");
    let failure = refused(options, missing, |stream| assert_peer_closed(&stream));
    assert_eq!(
        failure,
        (libc::ENOENT, "shared lane region is unavailable".to_owned())
    );
    // The object is not as long as the credential says.
    let mut longer = region;
    longer.bytes += 16_384;
    let failure = refused(options, longer, |stream| assert_peer_closed(&stream));
    assert_eq!(failure.1, "shared lane region is unavailable");
    // A config on another link, on no link, and one with no channel.
    for named in [[0x4d; 16], [0; 16]] {
        let other = Attach {
            named,
            ..Attach::on(region.link, FIRST)
        };
        assert_eq!(
            refused(options, region, answered(other, idle())),
            unsafe_config
        );
    }
    let unnumbered = Attach::on(region.link, 0);
    assert_eq!(
        refused(options, region, answered(unnumbered, idle())),
        unsafe_config
    );
    // A config with the slot or the depth of TCP's frames.
    for (at, value) in [
        (16, protocol::TLShareSlotBytes),
        (20, protocol::TLShareDepth),
    ] {
        let failure = refused(options, region, move |mut stream| {
            let mut hello = [0u8; size_of::<protocol::TLShareHelloWire>()];
            stream.read_exact(&mut hello).unwrap();
            let mut answer = config(trust, share, 0, false, false);
            put_u32(&mut answer, 120, FIRST);
            answer[36..52].copy_from_slice(&region.link);
            put_u32(&mut answer, at, value as u32);
            stream.write_all(&answer).unwrap();
            assert_peer_closed(&stream);
        });
        assert_eq!(failure, unsafe_config, "the config's word at {at}");
    }
    // An Accepted with a nonce is a proved queue pair's, which the lane
    // has none of.
    let nonced = Attach {
        nonce: [0x63; 32],
        ..Attach::on(region.link, FIRST)
    };
    assert_eq!(
        refused(options, region, answered(nonced, idle())),
        (
            libc::EPROTO,
            "share lane attachment was not accepted".to_owned()
        )
    );
    // Nobody binds the channel. The handshake waits for the Agent until its
    // deadline, which it set before its hello: the hello's send moves the
    // handshake's clock past it, and the answers are already there.
    {
        let (client, mut stream) = UnixStream::pair().unwrap();
        let answer = Attach::on(region.link, FIRST);
        let mut answers = config(trust, share, 0, false, false);
        put_u32(&mut answers, 120, answer.channel);
        answers[36..52].copy_from_slice(&answer.named);
        let mut accepted = vec![0u8; 80];
        put_u32(&mut accepted, 0, protocol::TLShareRDMAProofMagic as u32);
        put_u32(&mut accepted, 4, protocol::TLShareRDMAProofVersion as u32);
        put_u32(&mut accepted, 8, protocol::TLShareRDMAProofAccepted as u32);
        accepted[48..64].copy_from_slice(&route.client);
        accepted[64..80].copy_from_slice(&route.server);
        answers.extend_from_slice(&accepted);
        stream.write_all(&answers).unwrap();
        let mut pending = options;
        pending.route.region = region;
        JUMPS.store(0, Ordering::SeqCst);
        JUMPED_WAITS.store(0, Ordering::SeqCst);
        JUMP_AFTER_SEND.store(client.as_raw_fd(), Ordering::SeqCst);
        let failure = Reader::connect(pending, client.into_raw_fd()).err();
        JUMPED.store(0, Ordering::SeqCst);
        assert_eq!(failure, Some(unattached(libc::ETIMEDOUT)));
        assert!(
            JUMPS.load(Ordering::SeqCst) > 0,
            "the deadline passed by the jump"
        );
        // The handshake's first look at the region found its deadline
        // passed: it never waited on the region for the Agent.
        assert_eq!(
            JUMPED_WAITS.load(Ordering::SeqCst),
            0,
            "the jump, not a wait, ended the handshake"
        );
        // The hello it sent, and nothing after.
        let mut hello = [0u8; size_of::<protocol::TLShareHelloWire>()];
        stream.read_exact(&mut hello).unwrap();
        assert_eq!(hello[128..144], region.link);
        assert_peer_closed(&stream);
    }
    assert!(folder.named(), "nothing bound the folder");
    // The Agent fails the folder while the handshake is under way: here a
    // config with a status reaches it, and the region carries that errno.
    let failing = {
        let folder = folder.clone();
        Box::new(move || {
            let mut refusal = stale_config();
            put_u32(&mut refusal, 8, libc::EACCES as u32);
            assert_eq!(folder.bind(&refusal), libc::EACCES);
        })
    };
    let answer = Attach::on(region.link, FIRST);
    assert_eq!(
        refused(options, region, answered(answer, failing)),
        unattached(libc::EACCES)
    );
    assert!(!folder.named(), "a failed folder's region has no name");
    assert!(folder.detach());
    // The Agent lets a folder go while the handshake is under way.
    let second = attach(peer, trust, share, &route);
    assert!(second.endpoint().is_none(), "the link is still up");
    assert_eq!(second.region().link, region.link);
    let letting = {
        let second = second.clone();
        Box::new(move || assert!(second.detach()))
    };
    assert_eq!(
        refused(options, second.region(), answered(answer, letting)),
        unattached(libc::EIO)
    );
    assert!(!second.named());
    // No lane ever attached: the link carried no cell, and goes when the
    // Agent retires it.
    assert_eq!((endpoint.controls(), endpoint.traffic()), (0, (0, 0)));
    retire_link(peer, &route, trust, share);
    assert!(
        eventually(|| endpoint.opens() == (1, 1)),
        "the link's queue pair is destroyed"
    );
}
