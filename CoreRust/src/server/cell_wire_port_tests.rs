//! The extension's port and the Agent's client channel against the real
//! server end: the cell wire model's server session (`serve`, over a real
//! file in a share's tree) on one end of the wire, and on the other the
//! Agent's lane with one folder's channel, which the folder's port reaches
//! through its region (cells/port_agent_tests.rs has the lane's thread and
//! the engines the test plays). What is read through the port is compared
//! with the file byte for byte, and what is written through it is read back
//! from the file.
//!
//! The server session serves one channel on its queue pair, so each
//! connection here has one folder.
//!
//! A session that ends its lane by itself leaves its client's requests
//! without an answer. The folder's extension then learns of it from its
//! TLS channel, and the Agent from its link. Here the test retires the
//! Agent's lane once the server's thread has returned (`retire`), and the
//! port's calls that waited fail with the lane's code.
use super::*;
use crate::cells::{
    port::{Fault, Seat},
    port_agent_tests::{
        ATTACHED, Bench, Folder, Reading, Wrote, batch, fetch, lapsing, read, store, write,
    },
};

const FAULTED: u32 = crate::region::TLRegionStateFaulted;
const LOST: u32 = crate::region::TLRegionStateLost;
const CANCEL: u32 = protocol::TLShareCellKindCancel;
const CANCELLED: u32 = libc::ECANCELED as u32;
const SENDS: usize = protocol::TLShareCellSendDepth as usize;

/// The Agent's lane on the client's end of the connection's wire. Its
/// thread is the client's end of the connection. The test's thread reads
/// the slowed clock while the lane lives (port_agent_tests.rs), so the
/// port's waits on it are hang guards, which a server's helper that starts
/// late does not reach.
fn agent(rig: &Rig, device: Box<Device>) -> Bench {
    let shared = Arc::clone(&rig.shared);
    Bench::beside(Arc::clone(&rig.wire), device, move |device| {
        attach(device, &shared, CLIENT)
    })
}
/// Rings the doorbell over TLS when the folder's lane may have gone idle,
/// as an engine does before its OPEN.
fn ring(rig: &Rig, folder: &Folder) {
    if folder.port.quiet() {
        rig.world(|w| w.tls.extend(doorbell()));
    }
}
/// Writes `bytes` into the file ranges `ranges` of `handle`, in order,
/// through the folder's port as request `id`: the table is cell 0 and the
/// data follows from cell 1.
fn put(folder: &Folder, id: u64, handle: u64, ranges: &[(usize, usize)], bytes: &[u8]) -> Wrote {
    let extents: Vec<_> = ranges
        .iter()
        .map(|&(at, length)| protocol::WriteExtent {
            offset: at as u64,
            length: length as u64,
        })
        .collect();
    let request = write(handle, extents.len() as u32, bytes.len() as u64);
    let payload = |sequence: u64| {
        let (offset, length) =
            cell::write_cell(extents.len(), bytes.len() as u64, sequence).unwrap();
        if sequence == 0 {
            let mut table = vec![0; length as usize];
            protocol::encode_write_extents(&extents, &mut table);
            return table;
        }
        bytes[offset as usize..][..length as usize].to_vec()
    };
    store(folder, id, &request, &payload, &|_| {}).expect("the write's answer")
}
/// Opens a write of `rewritten` bytes over the first `length` bytes of
/// `handle`'s file as request `id` and feeds every cell of it, with no wait
/// for an answer: the write's seat.
fn feed(folder: &Folder, id: u64, handle: u64, length: usize) -> Seat {
    let request = write(handle, 1, length as u64);
    let extents = [protocol::WriteExtent {
        offset: 0,
        length: length as u64,
    }];
    let Folder { port, pool, .. } = folder;
    let seat = port.open_write(id, &request, &|| 0).unwrap();
    for sequence in 0..1 + cell::cells(length as u64) {
        let (offset, bytes) = cell::write_cell(1, length as u64, sequence).unwrap();
        let payload: Vec<u8> = if sequence == 0 {
            let mut table = vec![0; bytes as usize];
            protocol::encode_write_extents(&extents, &mut table);
            table
        } else {
            let at = offset as usize;
            (at..at + bytes as usize).map(rewritten).collect()
        };
        let slot = folder.take(1)[0];
        folder.put(slot, &payload);
        assert_eq!(port.feed(seat, sequence, slot, pool, &|| 0), Ok(true));
    }
    seat
}
/// The whole runs at the start of the file at `path` that hold the bytes
/// of a write `feed` fed, of `length` bytes.
fn committed(path: &std::path::Path, length: usize) -> u64 {
    let written = std::fs::read(path).unwrap();
    let fresh = |r: &usize| {
        let at = r * RUN * PAYLOAD;
        (at..at + RUN * PAYLOAD).all(|i| written[i] == rewritten(i))
    };
    (0..length / (RUN * PAYLOAD)).take_while(fresh).count() as u64
}
/// A batch of six entries of 5000 bytes of `handle`'s file from `at`: six
/// cells, each short, so each one's payload is checked.
fn six(handle: u64, at: u64) -> cell::Request {
    let entries: Vec<_> = (0..6).map(|i| (handle, at + i * 100_000, 5000)).collect();
    batch(&entries)
}
/// Opens the batch `request` as request `id` and returns once the server
/// has posted its first cell, which the wire holds with every cell the
/// server sends behind it, while the client's cells move: until
/// `Wire::release` the batch is in flight at the server, and what the
/// folder opens meanwhile lands behind it.
fn in_flight(rig: &Rig, folder: &Folder, id: u64, request: &cell::Request) -> Reading {
    rig.tapped(|t| t.stall = Some((SERVER, DATA, id, 0)));
    let reading = Reading::open(folder, id, request);
    until("the batch's first cell", || {
        rig.tapped(|t| t.stall.is_none())
    });
    reading
}
/// Retires the Agent's lane, as its link's thread does once its peer's
/// queue pair is gone: the folder's region is lost, and the port's calls
/// fail with the lane's code.
fn retire(bench: &Bench) {
    let retired = bench.lane(|stage| stage.agent.retire(libc::ECONNRESET));
    assert_eq!(retired, libc::ECONNRESET);
}

/// Reads through the port, served by the real server from the wire file: a
/// batch of mixed entries, two batches side by side, the whole file as one
/// stream read of two windows, damaged cells the Agent asks for again, and
/// the server's refusals. Every cell the port reports ready holds the
/// file's bytes. A refusal is one FINAL and leaves the lane to serve the
/// next read. Only the refusal of a batch for revoked admission, EACCES,
/// also ends the lane, with TLS still open.
#[test]
fn port_reads_through_the_agent_hold_the_files_bytes() {
    let file = file();
    let (rig, device) = Rig::connect(1000.);
    let s = share("port-reads", &file);
    let h = s.handle;
    let bench = agent(&rig, device);
    let folder = bench.folder(CHANNEL, 400);
    let content = |offset: u64, length: usize| file[offset as usize..][..length].to_vec();
    thread::scope(|scope| {
        let server = rig.serve(scope, &s, false, true);
        let _hangup = rig.hangup();
        // A batch of 16 KiB, 64 KiB and a byte, and 1 MiB: ready entry by
        // entry.
        ring(&rig, &folder);
        let request = batch(&[
            (h, 100_000, 16 * 1024),
            (h, 5, 65_537),
            (h, 3 * MIB as u64, MIB as u32),
        ]);
        let seen = fetch(&folder, 101, &request, &content).unwrap();
        assert!(
            seen.iter().all(|ready| [1, 3, 19].contains(ready)),
            "{seen:?}"
        );
        assert_eq!(seen.last(), Some(&19));
        bench.settle();
        rig.doorbells(1);
        assert_eq!(
            rig.control(CLIENT, 0),
            [(REQUEST, 101, 0, 0), (ACK, 101, 19, 0)]
        );
        assert_eq!(rig.data(SERVER, 101, 0), 19);

        // Two batches side by side, the second one's REQUEST behind the
        // first one's.
        let mark = rig.mark();
        let first = batch(&[(h, 0, 300_000), (h, 9 * MIB as u64, MIB as u32)]);
        let second = batch(&[(h, 4096, 4096), (h, MIB as u64, 65_536), (h, 9, 131_073)]);
        let mut one = Reading::open(&folder, 102, &first);
        let mut two = Reading::open(&folder, 103, &second);
        assert_eq!(two.follow(&folder, &content).unwrap().last(), Some(&5));
        assert_eq!(one.follow(&folder, &content).unwrap().last(), Some(&21));
        two.close(&folder);
        one.close(&folder);
        bench.settle();
        let requests: Vec<u64> = rig
            .control(CLIENT, mark)
            .iter()
            .filter(|cell| cell.0 == REQUEST)
            .map(|cell| cell.1)
            .collect();
        assert_eq!(requests, [102, 103]);
        assert_eq!(
            (rig.acks(102, mark), rig.acks(103, mark)),
            (vec![(21, 0)], vec![(5, 0)])
        );

        // The whole file as one stream read: 24 MiB, one 384-cell window,
        // ready by groups of 48 cells with no mid-read ACK.
        let mark = rig.mark();
        let request = read(h, 0, FILE as u64);
        let seen = fetch(&folder, 104, &request, &content).unwrap();
        assert!(
            seen.iter()
                .all(|&ready| u64::from(ready).is_multiple_of(GROUP)),
            "{seen:?}"
        );
        assert_eq!(seen.last(), Some(&384));
        bench.settle();
        assert_eq!(rig.acks(104, mark), [(READ_WINDOW, 0)]);
        assert_eq!(rig.data(SERVER, 104, mark) as u64, READ_WINDOW);

        // A damaged cell of a batch: the Agent asks for the entries from
        // the cell's own again, and the port reports only the file's bytes.
        let mark = rig.mark();
        rig.damage(SERVER, 105, 4);
        let entries: Vec<_> = (0..6).map(|i| (h, i * 100_000, 5000)).collect();
        let seen = fetch(&folder, 105, &batch(&entries), &content).unwrap();
        assert_eq!(seen.last(), Some(&6));
        bench.settle();
        assert_eq!(rig.acks(105, mark), [(4, BAD), (6, 0)]);
        assert_eq!(rig.data(SERVER, 105, mark), 6 + 2);

        // A damaged cell in the second half of a 24 MiB stream read, and one
        // from the second group on: the pass is sent again from the cell's
        // group.
        for (id, from) in [(106, 4 * GROUP), (107, GROUP)] {
            let mark = rig.mark();
            rig.damage(SERVER, id, from);
            let request = read(h, 0, FILE as u64 - 100);
            let seen = fetch(&folder, id, &request, &content).unwrap();
            assert!(
                seen.iter()
                    .all(|&ready| u64::from(ready).is_multiple_of(GROUP)),
                "{seen:?}"
            );
            bench.settle();
            let bad = rig.damaged(id);
            assert!(bad >= from);
            assert_eq!(rig.acks(id, mark), read_acks(READ_WINDOW, Some(bad)));
        }

        // The server's refusals: an unknown handle and a range past the
        // end for a READ, and an unknown handle in a batch. Each is the
        // port's refusal, and the seat serves the next read.
        let refusals = [
            (108, read(999, 0, 2 * MIB as u64), libc::EBADF),
            (109, read(h, FILE as u64 - 1, 2 * MIB as u64), libc::EIO),
            (110, batch(&[(h, 0, 4096), (999, 0, 1)]), libc::EBADF),
        ];
        for (id, request, expected) in refusals {
            let mark = rig.mark();
            assert_eq!(
                fetch(&folder, id, &request, &content),
                Err(Fault::Refused(expected))
            );
            bench.settle();
            assert_eq!(rig.answers(mark), [(FINAL, 0, expected as u32, REFUSED)]);
            assert_eq!(folder.port.state(), ATTACHED);
        }
        let request = read(h, 4096, 12 * MIB as u64 + 1);
        fetch(&folder, 111, &request, &content).unwrap();
        // The status the serving Mac injects into a batch's checks refuses
        // the batch the same way.
        let mark = rig.mark();
        rig.world(|w| w.inject = [libc::EBADF].into());
        assert_eq!(
            fetch(&folder, 112, &six(h, 0), &content),
            Err(Fault::Refused(libc::EBADF))
        );
        fetch(&folder, 113, &six(h, 0), &content).unwrap();
        bench.settle();
        assert_eq!(rig.answers(mark), [(FINAL, 0, libc::EBADF as u32, REFUSED)]);

        // Revoked admission: the batch is refused with EACCES, and the
        // session ends its lane.
        let mark = rig.mark();
        s.server.lock().resolve_mut(s.r).unwrap().connected = false;
        assert_eq!(
            fetch(&folder, 114, &six(h, 0), &content),
            Err(Fault::Refused(libc::EACCES))
        );
        assert_eq!(server.join().unwrap(), -1);
        assert_eq!(
            rig.answers(mark),
            [(FINAL, 0, libc::EACCES as u32, REFUSED)]
        );
        assert_eq!(folder.port.state(), ATTACHED);
        bench.end(&[&folder]);
    });
    rig.world(|w| {
        assert_eq!(w.tls_writes, 0, "no step over cells answers on TLS");
        assert!(w.tls.is_empty() && w.doorbells == 1);
    });
    assert_eq!(rig.failures(), [""; 0]);
}

/// A batch whose fifth cell lands damaged in every pass: the Agent asks for
/// it three times and then fails the read with EIO and closes the folder's
/// channel with it, as faulted: the passes were the server's. The port's
/// wait is that failure, and no fourth retry leaves.
#[test]
fn port_reads_past_the_retry_limit_fail_the_folders_lane() {
    let file = file();
    let (rig, device) = Rig::connect(1000.);
    let s = share("port-spent", &file);
    let bench = agent(&rig, device);
    let folder = bench.folder(CHANNEL, 64);
    let content = |offset: u64, length: usize| file[offset as usize..][..length].to_vec();
    let registry = registry(QUICK);
    thread::scope(|scope| {
        let server = rig.serve_in(scope, registry, &s, false, true);
        let _hangup = rig.hangup();
        let key = connection::key(&s.server, Role::Primary(s.r), &route());
        let link = registry.find(&key.expect("the session's entry"), &LINK);
        let link = link.expect("the server's link");
        ring(&rig, &folder);
        let entries: Vec<_> = (0..6).map(|i| (s.handle, i * 100_000, 5000)).collect();
        rig.damage_each(SERVER, 101, 4, 4);
        // The wire holds the Agent's first retry ACK until the engine has
        // seen the entries ahead of the damaged one, which are right.
        rig.tapped(|t| t.hold_at = Some((CLIENT, 101, 4)));
        let mut reading = Reading::open(&folder, 101, &batch(&entries));
        assert_eq!(reading.wait(&folder, 4, &content), Ok(4));
        rig.tapped(|t| (t.hold_at, t.frozen) = (None, false));
        rig.wire.release();
        assert_eq!(
            reading.wait(&folder, 5, &content),
            Err(Fault::Failed(libc::EIO))
        );
        reading.abandon(&folder);
        bench.until("the channel's end", |stage| stage.agent.lane.open() == 0);
        assert_eq!(folder.port.state(), FAULTED);
        let next = batch(&[(s.handle, 0, 1)]);
        assert_eq!(
            folder.port.open(102, &next, &folder.take(1), &|| 0).err(),
            Some(libc::EIO)
        );
        bench.settle();
        // The Agent's lane still takes the server's cells, so the server's
        // last pass completes and the server waits for its ACK. Its link
        // has every slot of that pass back once its cells completed, and
        // settles what the session owes in the same turn. The second
        // liveness check after that turn comes from a step of the session
        // that began after it, so the check that finds TLS closed finds
        // the server not sending.
        until("the server's last pass", || {
            link.pool().free() == SERVER_SLOTS - RECEIVES
        });
        let turns = link.turns();
        until("the link's turn after it", || link.turns() > turns);
        let checks = rig.world(|w| w.checks);
        until("two of the session's checks after it", || {
            rig.world(|w| w.checks >= checks + 2)
        });
        assert_eq!(rig.acks(101, 0), [(4, BAD); 3]);
        assert_eq!(rig.data(SERVER, 101, 0), 6 + 3 * 2);
        rig.close();
        assert_eq!(server.join().unwrap(), -1);
    });
    // The server's read ends with its TLS channel.
    let lost = format!("failure read_uplink {}", libc::ECONNRESET);
    assert_eq!(rig.failures(), [lost]);
}

/// A write whose same cell lands damaged in every pass: the server asks for
/// it three times, which the port answers with three retries, and then ends
/// the write with EBADMSG in its FINAL, which is the port's last answer.
/// The Agent takes the server's limit as the write's end, not as a fault of
/// the server's: the folder's region stays attached.
#[test]
fn port_writes_past_the_servers_retry_limit_end_with_its_final() {
    let file = file();
    let (rig, device) = Rig::connect(1000.);
    let s = share("port-spent-write", &file);
    let bench = agent(&rig, device);
    let folder = bench.folder(CHANNEL, 64);
    thread::scope(|scope| {
        let server = rig.serve(scope, &s, false, true);
        let _hangup = rig.hangup();
        ring(&rig, &folder);
        rig.damage_each(CLIENT, 101, 1, 4);
        let bytes: Vec<u8> = (0..2 * PAYLOAD + 9).map(rewritten).collect();
        let wrote = put(&folder, 101, s.writer, &[(0, bytes.len())], &bytes);
        let bad = rig.damaged(101);
        assert_eq!(
            (wrote.status, wrote.refused, &wrote.rewinds),
            (BAD, false, &vec![bad; 3])
        );
        let response = Response(wrote.response.expect("a write's response"));
        assert!(response.valid(101));
        assert_eq!(response.status(), libc::EBADMSG);
        // The server ends its lane with the write.
        assert_eq!(server.join().unwrap(), -1);
        assert_eq!(
            rig.answers(0),
            [
                (ACK, bad, BAD, 0),
                (ACK, bad, BAD, 0),
                (ACK, bad, BAD, 0),
                (FINAL, 0, BAD, CHECKED)
            ]
        );
        assert_eq!(folder.port.state(), ATTACHED);
        bench.end(&[&folder]);
    });
    assert_eq!(rig.failures(), [""; 0]);
    // The cells ahead of the damaged one were committed, and nothing else.
    let written = std::fs::read(&s.path).unwrap();
    let ahead = (rig.damaged(101) as usize - 1) * PAYLOAD;
    assert!((0..ahead).all(|i| written[i] == rewritten(i)));
    assert!((ahead..FILE).all(|i| written[i] == pattern(i)));
}

/// Writes through the port, served by the real server into the wire file:
/// one cell, several windows with a cell damaged on the wire, a table of
/// several ranges that is itself damaged, a refusal, a file error, and
/// writes that end at a window's last cell and one cell past it. The port's
/// answers are the server's, and the file ends with the bytes the engine
/// fed, the cells of a rewind fed again.
#[test]
fn port_writes_through_the_agent_reach_the_file() {
    let file = file();
    let (rig, device) = Rig::connect(1000.);
    let s = share("port-writes", &file);
    let bench = agent(&rig, device);
    let folder = bench.folder(CHANNEL, 256);
    let source = |at: usize, n: usize| (at..at + n).map(rewritten).collect::<Vec<_>>();
    // Out of file order, inside the file and past its end as it is then,
    // one range crossing both 1 MiB boundaries of the data and one a
    // single byte.
    let ranges = [
        (FILE + 3 * MIB, 16384),
        (100, 4096),
        (FILE + MIB - 7, MIB + 20),
        (5000, 1),
    ];
    let scattered: Vec<u8> = ranges
        .iter()
        .flat_map(|&(at, length)| (at..at + length).map(rewritten))
        .collect();
    let long = 30 * MIB - 11;
    thread::scope(|scope| {
        let server = rig.serve(scope, &s, false, true);
        let _hangup = rig.hangup();
        // A single cell past the end of the file: the FINAL's response
        // record names the write, its handle, its bytes and the file's new
        // length.
        ring(&rig, &folder);
        let wrote = put(&folder, 101, s.writer, &[(FILE, 4096)], &source(FILE, 4096));
        assert_eq!(
            (wrote.status, wrote.refused, &wrote.rewinds),
            (0, false, &vec![])
        );
        let response = Response(wrote.response.expect("a write's response"));
        assert!(response.valid(101));
        assert_eq!(
            (response.status(), response.handle(), response.transferred()),
            (0, s.writer, 4096)
        );
        assert_eq!(response.u64(48), (FILE + 4096) as u64);
        bench.settle();
        rig.doorbells(1);
        assert_eq!(rig.answers(0), [(FINAL, 0, 0, CHECKED)]);

        // Thirty MiB behind the table, over three windows, with a damaged
        // cell past the first: the server asks for it again at its
        // window's end, the port answers with the retry, the engine feeds
        // again from the cell, and nothing is lost.
        let at = FILE + 20 * MIB;
        let mark = rig.mark();
        rig.damage(CLIENT, 102, 1 + WRITE_WINDOW + 30);
        let wrote = put(&folder, 102, s.writer, &[(at, long)], &source(at, long));
        let bad = rig.damaged(102);
        assert!(bad > WRITE_WINDOW);
        assert_eq!((wrote.status, wrote.refused), (0, false));
        assert_eq!(wrote.rewinds, [bad]);
        let response = Response(wrote.response.expect("a write's response"));
        assert_eq!(response.transferred(), long as u64);
        assert_eq!(response.u64(48), (at + long) as u64);
        bench.settle();
        let cells = 1 + cell::cells(long as u64);
        assert!(cells > 385);
        assert_eq!(rig.answers(mark), write_answers(cells, Some(bad)));
        // The cells from the damaged one to its window's end went twice.
        let end = (1 + (bad - 1) / WRITE_WINDOW * WRITE_WINDOW + WRITE_WINDOW).min(cells);
        assert_eq!(rig.data(CLIENT, 102, mark) as u64, cells + end - bad);

        // Scattered ranges under one table, which lands damaged: the
        // server asks for the write again from its table.
        let mark = rig.mark();
        rig.damage(CLIENT, 103, 0);
        let wrote = put(&folder, 103, s.writer, &ranges, &scattered);
        assert_eq!((wrote.status, wrote.refused), (0, false));
        assert_eq!(wrote.rewinds, [0]);
        let response = Response(wrote.response.expect("a write's response"));
        assert_eq!(response.transferred(), scattered.len() as u64);
        bench.settle();
        assert_eq!(rig.damaged(103), 0);
        assert_eq!(
            rig.answers(mark),
            [(ACK, 0, BAD, 0), (FINAL, 0, 0, CHECKED)]
        );

        // A refused write (a read-only handle) of 13 MiB: one FINAL, which
        // is the port's refusal, whatever the engine had fed. The lane goes
        // on.
        let mark = rig.mark();
        let wrote = put(
            &folder,
            104,
            s.handle,
            &[(0, 13 * MIB - 9)],
            &source(0, 13 * MIB - 9),
        );
        assert_eq!(
            (wrote.status, wrote.refused, &wrote.rewinds),
            (libc::EACCES as u32, true, &vec![])
        );
        bench.settle();
        assert_eq!(
            rig.answers(mark),
            [(FINAL, 0, libc::EACCES as u32, CHECKED | REFUSED)]
        );
        assert!(rig.data(CLIENT, 104, mark) as u64 <= 1 + WRITE_WINDOW);
        assert_eq!(folder.port.state(), ATTACHED);

        // A file error mid-window: the FINAL carries the written prefix,
        // and the lane goes on.
        let at = FILE + 4096;
        *s.files.full_at.lock().unwrap() = Some((at + 5 * MIB + 100) as u64);
        let mark = rig.mark();
        let wrote = put(
            &folder,
            105,
            s.writer,
            &[(at, 13 * MIB)],
            &source(at, 13 * MIB),
        );
        assert_eq!(
            (wrote.status, wrote.refused, &wrote.rewinds),
            (libc::ENOSPC as u32, false, &vec![])
        );
        let response = Response(wrote.response.expect("a write's response"));
        assert_eq!(response.status(), libc::ENOSPC);
        assert_eq!(response.transferred(), 5 * MIB as u64 + 100);
        bench.settle();
        assert_eq!(
            rig.answers(mark),
            [(FINAL, 0, libc::ENOSPC as u32, CHECKED)]
        );
        *s.files.full_at.lock().unwrap() = None;
        assert_eq!(folder.port.state(), ATTACHED);

        // What the port wrote, read back through the port.
        let written = |offset: u64, length: usize| source(offset as usize, length);
        let request = batch(&[
            (s.handle, FILE as u64, 4096),
            (s.handle, (FILE + 20 * MIB) as u64 + 77, MIB as u32),
            (s.handle, (FILE + 3 * MIB) as u64, 16384),
            (s.handle, 5000, 1),
        ]);
        fetch(&folder, 106, &request, &written).unwrap();

        // Writes that end at a window's last cell and one cell past it: an
        // ACK after each window but the last, then the FINAL. They write
        // the file's own bytes.
        for (id, length) in [(107, 12 * MIB), (108, 12 * MIB + 1)] {
            let mark = rig.mark();
            let own = &file[MIB..MIB + length];
            let wrote = put(&folder, id, s.writer, &[(MIB, length)], own);
            assert_eq!(
                (wrote.status, wrote.refused, &wrote.rewinds),
                (0, false, &vec![]),
                "{length}"
            );
            bench.settle();
            let cells = 1 + cell::cells(length as u64);
            assert_eq!(rig.answers(mark), write_answers(cells, None), "{length}");
        }

        bench.end(&[&folder]);
        rig.close();
        assert_eq!(server.join().unwrap(), -1);
    });
    let written = std::fs::read(&s.path).unwrap();
    assert_eq!(written.len(), FILE + 50 * MIB - 11);
    let inside = |i: usize| ranges.iter().any(|&(at, n)| (at..at + n).contains(&i));
    let fresh = |i: usize| {
        (FILE..FILE + 4096 + 5 * MIB + 100).contains(&i) || i >= FILE + 20 * MIB || inside(i)
    };
    let wrong = written.iter().enumerate().position(|(i, &byte)| {
        let expected = if fresh(i) {
            rewritten(i)
        } else if i < FILE {
            file[i]
        } else {
            0
        };
        byte != expected
    });
    assert_eq!(wrong, None, "the first byte that is not the file's");
    rig.world(|w| {
        assert_eq!(w.tls_writes, 0, "no step over cells answers on TLS");
        assert!(w.tls.is_empty() && w.doorbells == 1);
    });
    assert_eq!(rig.failures(), [""; 0]);
}

/// A stream read the port gives up at its deadline, against the real
/// server. The wire stops in the middle of the read's second window: the
/// port's wait lapses, the Agent ends the read on its seat, and the wait
/// returns ETIMEDOUT with the port alive. Once the wire moves again the
/// server takes the CANCEL, stops the read where it is, and answers with
/// one FINAL that says ECANCELED; it reports the read as cancelled and its
/// lane goes on. The cells that land for the read meanwhile are dropped,
/// and the folder's next reads hold the file's bytes.
#[test]
fn a_port_read_given_up_at_its_deadline_is_cancelled_at_the_server() {
    let file = file();
    let (rig, device) = Rig::connect(1000.);
    let s = share("port-cancel-read", &file);
    let h = s.handle;
    let bench = agent(&rig, device);
    let folder = bench.folder(CHANNEL, 400);
    let content = |offset: u64, length: usize| file[offset as usize..][..length].to_vec();
    thread::scope(|scope| {
        let server = rig.serve(scope, &s, false, true);
        let _hangup = rig.hangup();
        ring(&rig, &folder);
        // The whole file: one 24 MiB window (384 cells). The wire holds the
        // server's cell 250 and everything behind it, either way.
        let held = 5 * GROUP + 10;
        rig.tapped(|t| t.hold_at = Some((SERVER, 101, held)));
        let request = read(h, 0, FILE as u64);
        let mut reading = Reading::open(&folder, 101, &request);
        let ready = (5 * GROUP) as u32;
        assert_eq!(reading.wait(&folder, ready, &content), Ok(ready));
        until("the held cell", || rig.tapped(|t| t.frozen));
        let before = reading.snapshot(&folder, ready);
        assert_eq!(
            reading.lapse(&folder, ready + 1),
            Err(Fault::Failed(libc::ETIMEDOUT))
        );
        assert_eq!((folder.port.ended(), folder.port.state()), (0, ATTACHED));

        // The wire moves again: the cells in flight land and are dropped,
        // and the CANCEL reaches the server before any ACK was due.
        rig.tapped(|t| (t.hold_at, t.frozen) = (None, false));
        rig.wire.release();
        until("the server's FINAL", || !rig.answers(0).is_empty());
        bench.settle();
        assert_eq!(rig.answers(0), [(FINAL, 0, CANCELLED, 0)]);
        assert_eq!(
            rig.control(CLIENT, 0),
            [(REQUEST, 101, 0, 0), (CANCEL, 101, 0, 0)]
        );
        // The server sent the cells it had posted when the CANCEL landed,
        // and none after it: less than the read.
        let sent = rig.data(SERVER, 101, 0) as u64;
        assert!((held + 1..READ_WINDOW).contains(&sent), "{sent} cells");
        // Nothing landed in the read's slots after its end.
        assert_eq!(reading.snapshot(&folder, ready), before);
        reading.abandon(&folder);

        // The folder reads on, on the same lane and the same seat.
        let mark = rig.mark();
        let request = read(h, 4096, 12 * MIB as u64 + 1);
        let seen = fetch(&folder, 102, &request, &content).unwrap();
        assert_eq!(seen.last(), Some(&193));
        let entries = batch(&[(h, 100_000, 16 * 1024), (h, 5, 65_537)]);
        fetch(&folder, 103, &entries, &content).unwrap();
        bench.settle();
        assert_eq!(rig.acks(102, mark), [(193, 0)]);
        assert_eq!(folder.port.state(), ATTACHED);

        bench.end(&[&folder]);
        // The port has the batch's every cell before its closing ACK
        // leaves: the batch is over once the session keeps warm.
        rig.keeping_warm();
        rig.close();
        assert_eq!(server.join().unwrap(), -1);
    });
    // The server reported the read as cancelled, and no other failure.
    let cancelled = format!("failure read_cancelled {}", libc::ECANCELED);
    assert_eq!(rig.failures(), [cancelled]);
}

/// A write the port gives up at its deadline, against the real server. The
/// wire stops in the middle of the write's first window: the wait for the
/// write's FINAL lapses and returns ETIMEDOUT, with the port alive and its
/// slots back. Once the wire moves again the server takes the cells that
/// were in flight and then the CANCEL: it discards the cells it had staged,
/// answers with one FINAL that says ECANCELED, and its lane goes on. The
/// file holds whole runs of the write's first cells and nothing else of it,
/// and the folder's next write reaches the file.
#[test]
fn a_port_write_given_up_at_its_deadline_keeps_only_committed_bytes() {
    let file = file();
    let (rig, device) = Rig::connect(1000.);
    let s = share("port-cancel-write", &file);
    let bench = agent(&rig, device);
    let folder = bench.folder(CHANNEL, 256);
    let length = 13 * MIB;
    let run = (RUN * PAYLOAD) as u64;
    // The whole runs at the start of the file that hold the write's bytes.
    let committed = || committed(&s.path, length);
    thread::scope(|scope| {
        let server = rig.serve(scope, &s, false, true);
        let _hangup = rig.hangup();
        ring(&rig, &folder);
        // The table and 99 cells of data land, and nothing behind them.
        rig.tapped(|t| t.hold_at = Some((CLIENT, 101, 100)));
        let Folder { port, pool, .. } = &folder;
        let seat = feed(&folder, 101, s.writer, length);
        until("the held cell", || rig.tapped(|t| t.frozen));
        // The server commits the runs that landed whole: six of them.
        until("the first runs in the file", || committed() == 6);
        let answer = lapsing(|live| port.answer(seat, true, pool, live));
        assert_eq!(answer, Err(libc::ETIMEDOUT));
        assert_eq!((port.ended(), port.state()), (0, ATTACHED));
        assert_eq!(pool.free(), folder.slots as usize);

        rig.tapped(|t| (t.hold_at, t.frozen) = (None, false));
        rig.wire.release();
        until("the server's FINAL", || !rig.answers(0).is_empty());
        bench.settle();
        // No ACK: the window never ended. One FINAL, with no response.
        assert_eq!(rig.answers(0), [(FINAL, 0, CANCELLED, 0)]);
        let control = rig.control(CLIENT, 0);
        assert_eq!(control, [(REQUEST, 101, 0, 0), (CANCEL, 101, 0, 0)]);
        // The cells in flight when the wire stopped landed ahead of the
        // CANCEL, and no cell of the write was posted behind it.
        let sent = rig.data(CLIENT, 101, 0) as u64;
        assert!((101..=100 + SENDS as u64).contains(&sent), "{sent} cells");
        let last = rig.tapped(|t| t.cells.last().map(|(end, h)| (*end, h.kind)));
        assert_eq!(last, Some((SERVER, FINAL)));
        // What the server committed stays: whole runs of the cells that
        // landed, and at least those that landed before the wire stopped.
        let runs = committed();
        assert!((6..=(sent - 1) / RUN as u64).contains(&runs), "{runs} runs");
        let written = std::fs::read(&s.path).unwrap();
        assert_eq!(written.len(), FILE);
        let kept = (runs * run) as usize;
        assert!((kept..FILE).all(|i| written[i] == pattern(i)));

        // The folder writes on, on the same lane.
        let mark = rig.mark();
        let bytes: Vec<u8> = (FILE..FILE + 4096).map(rewritten).collect();
        let wrote = put(&folder, 102, s.writer, &[(FILE, 4096)], &bytes);
        assert_eq!(
            (wrote.status, wrote.refused, &wrote.rewinds),
            (0, false, &vec![])
        );
        bench.settle();
        assert_eq!(rig.answers(mark), [(FINAL, 0, 0, CHECKED)]);
        assert_eq!(folder.port.state(), ATTACHED);

        bench.end(&[&folder]);
        rig.close();
        assert_eq!(server.join().unwrap(), -1);
        let written = std::fs::read(&s.path).unwrap();
        assert_eq!(written.len(), FILE + 4096);
        assert!((0..kept).all(|i| written[i] == rewritten(i)));
        assert!((kept..FILE).all(|i| written[i] == pattern(i)));
        assert!((FILE..FILE + 4096).all(|i| written[i] == rewritten(i)));
    });
    assert_eq!(rig.failures(), [""; 0]);
}

/// Batches the folder opens beside a batch in flight at the server, whose
/// cells the wire holds until the second batch's REQUEST has landed. A
/// second batch is served behind the first, and a cell of each lands
/// damaged: each one's pass is sent again from that cell's entry, and
/// nothing else of either is sent twice. A second batch the server's
/// checks refuse gets one FINAL in its place: the first, a cell of which
/// lands damaged, ends as it would alone, and the lane serves the next
/// batch. A second batch whose checks find admission revoked gets its FINAL
/// too, and the session ends its lane at the first's retry ACK, which it
/// does not serve: it reports one read failure, the refusal's, and the
/// first's wait at the port fails once the lane is gone.
#[test]
fn batches_beside_a_batch_in_flight_are_served_refused_or_end_the_lane() {
    let file = file();
    let (rig, device) = Rig::connect(1000.);
    let s = share("port-beside", &file);
    let h = s.handle;
    let bench = agent(&rig, device);
    let folder = bench.folder(CHANNEL, 64);
    let content = |offset: u64, length: usize| file[offset as usize..][..length].to_vec();
    thread::scope(|scope| {
        let server = rig.serve(scope, &s, false, true);
        let _hangup = rig.hangup();
        ring(&rig, &folder);
        // The first batch's fifth cell and the second's fourth land
        // damaged, with the second's cells queued behind the first's.
        rig.damage(SERVER, 101, 4);
        rig.damage(SERVER, 102, 3);
        let mut one = in_flight(&rig, &folder, 101, &six(h, 0));
        let mut two = Reading::open(&folder, 102, &six(h, 1_000_000));
        until("the second batch's cells", || rig.data(SERVER, 102, 0) != 0);
        rig.wire.release();
        assert_eq!(two.follow(&folder, &content).unwrap().last(), Some(&6));
        assert_eq!(one.follow(&folder, &content).unwrap().last(), Some(&6));
        two.close(&folder);
        one.close(&folder);
        bench.settle();
        assert_eq!(
            (rig.acks(101, 0), rig.acks(102, 0)),
            (vec![(4, BAD), (6, 0)], vec![(3, BAD), (6, 0)])
        );
        // Each batch's retried entries were sent twice, and the rest once.
        assert_eq!(
            (rig.data(SERVER, 101, 0), rig.data(SERVER, 102, 0)),
            (6 + 2, 6 + 3)
        );
        assert_eq!(rig.answers(0), []);

        // The second batch names a handle the server does not know, and
        // the first batch's fifth cell lands damaged. The refusal waits on
        // the link behind the first's cells.
        let mark = rig.mark();
        rig.damage(SERVER, 103, 4);
        let mut one = in_flight(&rig, &folder, 103, &six(h, 0));
        let unknown = batch(&[(999, 0, 4096), (h, 1, 1)]);
        let mut two = Reading::open(&folder, 104, &unknown);
        until("the second batch's refusal", || {
            !rig.answers(mark).is_empty()
        });
        rig.wire.release();
        assert_eq!(
            two.wait(&folder, 1, &content),
            Err(Fault::Refused(libc::EBADF))
        );
        two.abandon(&folder);
        assert_eq!(one.follow(&folder, &content).unwrap().last(), Some(&6));
        one.close(&folder);
        bench.settle();
        assert_eq!(rig.answers(mark), [(FINAL, 0, libc::EBADF as u32, REFUSED)]);
        assert_eq!(rig.acks(103, mark), [(4, BAD), (6, 0)]);
        assert_eq!(
            (rig.data(SERVER, 103, mark), rig.data(SERVER, 104, mark)),
            (6 + 2, 0)
        );
        assert_eq!(folder.port.state(), ATTACHED);
        fetch(&folder, 105, &six(h, 0), &content).unwrap();
        bench.settle();

        // The second batch's checks find admission revoked, by the status
        // the serving Mac injects into them, and the first batch's fifth
        // cell lands damaged.
        let mark = rig.mark();
        rig.world(|w| w.inject = [0, libc::EACCES].into());
        rig.damage(SERVER, 106, 4);
        let mut one = in_flight(&rig, &folder, 106, &six(h, 0));
        let mut two = Reading::open(&folder, 107, &six(h, 1_000_000));
        until("the second batch's checks", || {
            rig.world(|w| w.inject.is_empty())
        });
        rig.wire.release();
        assert_eq!(
            two.wait(&folder, 1, &content),
            Err(Fault::Refused(libc::EACCES))
        );
        two.abandon(&folder);
        // No test closed TLS: the session ended its lane.
        assert_eq!(server.join().unwrap(), -1);
        assert_eq!(
            rig.control(CLIENT, mark),
            [
                (REQUEST, 106, 0, 0),
                (REQUEST, 107, 0, 0),
                (ACK, 106, 4, BAD)
            ]
        );
        assert_eq!(
            rig.answers(mark),
            [(FINAL, 0, libc::EACCES as u32, REFUSED)]
        );
        // Nothing of the first was sent again, and nothing of the second.
        assert_eq!(
            (rig.data(SERVER, 106, mark), rig.data(SERVER, 107, mark)),
            (6, 0)
        );
        // The entries ahead of the damaged one are the port's, and the
        // rest never comes.
        assert_eq!(one.wait(&folder, 4, &content), Ok(4));
        retire(&bench);
        assert_eq!(
            one.wait(&folder, 5, &content),
            Err(Fault::Failed(libc::EIO))
        );
        one.abandon(&folder);
        assert_eq!(folder.port.state(), LOST);
        bench.end(&[&folder]);
    });
    let revoked = format!("failure read_successor_refused {}", libc::EACCES);
    assert_eq!(rig.failures(), [revoked]);
}

/// The session reads the serving Mac's fastReads setting as its idle lane
/// takes a read, at most once a second on its clock, and the value decides
/// the read's helpers. Off, the session's thread reads every part of the
/// file itself. Turned on within the second, the next read keeps the value
/// read. A second after that reading the next read reads the setting
/// again, and helpers read parts of the file.
#[test]
fn the_lane_reads_fast_reads_at_most_once_a_second() {
    let file = file();
    let (rig, device) = Rig::connect(1000.);
    let s = share("port-fast-reads", &file);
    let bench = agent(&rig, device);
    let folder = bench.folder(CHANNEL, 64);
    let content = |offset: u64, length: usize| file[offset as usize..][..length].to_vec();
    let entries: Vec<_> = (0..12).map(|i| (s.handle, i * 100_000, 5000)).collect();
    let request = batch(&entries);
    thread::scope(|scope| {
        let server = rig.serve(scope, &s, false, false);
        let _hangup = rig.hangup();
        ring(&rig, &folder);
        let step = |id| {
            fetch(&folder, id, &request, &content).unwrap();
            bench.settle();
        };
        let helped = s.files.helped();
        // The idle lane reads the setting as it takes a request: off, so
        // the session's thread prepares every part itself.
        step(101);
        assert_eq!(rig.world(|w| w.fast_reads_reads), 1);
        // Turned on within the second, the next request keeps the value
        // read. The session stays warm on its clock.
        rig.keeping_warm();
        rig.world(|w| {
            w.fast_reads_off = false;
            w.server_now += 0.6;
        });
        step(102);
        assert_eq!(rig.world(|w| w.fast_reads_reads), 1);
        assert_eq!(s.files.helped(), helped);
        // A second after that reading, the next request reads it again,
        // and its helpers prepare parts: the session thread's preads wait
        // for one of theirs.
        rig.keeping_warm();
        rig.world(|w| w.server_now += 0.6);
        s.files.await_helped.store(helped + 1, Relaxed);
        step(103);
        s.files.await_helped.store(0, Relaxed);
        assert!(
            !s.files.gave_up.load(Relaxed),
            "no helper read a part within {HELPER_WAIT:?}"
        );
        assert_eq!(rig.world(|w| w.fast_reads_reads), 2);
        assert!(s.files.helped() > helped);
        bench.end(&[&folder]);
        // The port has the read's every cell before its closing ACK
        // leaves: the read is over once the session keeps warm.
        rig.keeping_warm();
        rig.close();
        assert_eq!(server.join().unwrap(), -1);
    });
    assert_eq!(rig.failures(), [""; 0]);
}

/// A session whose keep-warm second has passed on its clock sleeps on its
/// TLS channel, a slice at a time. A doorbell on TLS wakes it, and it
/// serves the request that follows. A request sent with no doorbell is
/// served too: the sleeping session looks at its channel once per slice. A
/// stop ends the idle session, which returns as stopped.
#[test]
fn a_session_past_its_keep_warm_sleeps_on_tls_and_a_stop_ends_it() {
    let file = file();
    let (rig, device) = Rig::connect(1000.);
    let s = share("port-wake", &file);
    let bench = agent(&rig, device);
    let folder = bench.folder(CHANNEL, 64);
    let content = |offset: u64, length: usize| file[offset as usize..][..length].to_vec();
    let request = batch(&[(s.handle, 0, 4096)]);
    thread::scope(|scope| {
        let server = rig.serve(scope, &s, false, true);
        let _hangup = rig.hangup();
        let step = |id| {
            fetch(&folder, id, &request, &content).unwrap();
            bench.settle();
        };
        // The session's keep-warm ends, and it sleeps on TLS.
        let sleeps = || {
            rig.keeping_warm();
            rig.world(|w| {
                w.server_now += 2.;
                w.slices = 0;
            });
            until("the session asleep on TLS", || rig.world(|w| w.slices > 0));
        };
        rig.world(|w| w.tls.extend(doorbell()));
        step(101);
        rig.doorbells(1);
        sleeps();
        rig.world(|w| w.tls.extend(doorbell()));
        step(102);
        rig.doorbells(2);
        sleeps();
        step(103);
        assert_eq!(rig.world(|w| w.doorbells), 2);
        bench.end(&[&folder]);
        // The port has the batch's every cell before its closing ACK
        // leaves: the batch is over once the session keeps warm, and the
        // stop finds the session idle.
        rig.keeping_warm();
        rig.world(|w| w.stopped = true);
        assert_eq!(server.join().unwrap(), 0);
    });
    rig.world(|w| assert!(w.tls.is_empty() && w.tls_writes == 0));
    assert_eq!(rig.failures(), [""; 0]);
}

/// TLS carries no transfer of an RDMA lane: a Read, a Write or a ReadBatch
/// request there ends the lane before the server reads a body or sends a
/// reply, and no cell answers it.
#[test]
fn a_tls_transfer_request_ends_the_lane() {
    let file = file();
    for operation in [
        protocol::TLShareOperationRead,
        protocol::TLShareOperationWrite,
        protocol::TLShareOperationReadBatch,
    ] {
        // The client's end of the wire sends nothing.
        let (rig, _device) = Rig::connect(1000.);
        let s = share(&format!("port-tls-transfer-{operation}"), &file);
        let request = crate::response::transfer_request(operation as u64, 5, s.handle, 0, 1);
        rig.world(|w| {
            w.tls.extend(request);
            w.tls.extend([0xff; 25]);
        });
        thread::scope(|scope| {
            let server = rig.serve(scope, &s, false, true);
            let _hangup = rig.hangup();
            assert_eq!(server.join().unwrap(), -1, "operation {operation}");
        });
        assert_eq!(
            rig.world(|w| (w.tls.len(), w.tls_writes)),
            (25, 0),
            "operation {operation}"
        );
        assert_eq!(rig.answers(0), []);
        assert_eq!(rig.failures(), [""; 0]);
    }
}

/// A read that fails at the server ends the session's lane with no FINAL,
/// and the session reports the read's failure once. A stop of the session
/// while its READ's cells wait on the link ends the read with EINTR. A
/// file that reads up to its seventh MiB ends a READ and a batch with the
/// file's error, with TLS still open, once the cells of the parts before
/// it were sent. The cells that landed whole are the port's, and its wait
/// for more fails once the lane is gone.
#[test]
fn a_read_that_fails_at_the_server_ends_the_lane_without_a_final() {
    let file = file();
    for case in ["stop", "read", "batch"] {
        let (rig, device) = Rig::connect(1000.);
        let s = share(&format!("port-failed-{case}"), &file);
        let h = s.handle;
        let bench = agent(&rig, device);
        let folder = bench.folder(CHANNEL, 400);
        let content = |offset: u64, length: usize| file[offset as usize..][..length].to_vec();
        thread::scope(|scope| {
            let server = rig.serve(scope, &s, false, true);
            let _hangup = rig.hangup();
            ring(&rig, &folder);
            let request = match case {
                "stop" => {
                    // The wire holds the server's cell 100 and everything
                    // behind it.
                    rig.tapped(|t| t.hold_at = Some((SERVER, 101, 100)));
                    read(h, 0, FILE as u64)
                }
                "read" => read(h, 0, 12 * MIB as u64),
                _ => {
                    let entries: Vec<_> =
                        (0..12).map(|i| (h, i * MIB as u64, MIB as u32)).collect();
                    batch(&entries)
                }
            };
            if case != "stop" {
                *s.files.broken_at.lock().unwrap() = Some(6 * MIB as u64 + 5);
            }
            let mut reading = Reading::open(&folder, 101, &request);
            // Six MiB are whole at the port: two groups of a READ, or six
            // entries of the batch.
            let ready = 6 * RUN as u32;
            assert_eq!(reading.wait(&folder, ready, &content), Ok(ready), "{case}");
            if case == "stop" {
                until("the held cell", || rig.tapped(|t| t.frozen));
                rig.world(|w| w.stopped = true);
            }
            // No test closed TLS: the session ended its lane.
            assert_eq!(server.join().unwrap(), -1, "{case}");
            assert_eq!(rig.answers(0), [], "{case}");
            if case != "stop" {
                assert_eq!(rig.data(SERVER, 101, 0), 6 * RUN, "{case}");
            }
            retire(&bench);
            assert_eq!(
                reading.wait(&folder, ready + 1, &content),
                Err(Fault::Failed(libc::EIO)),
                "{case}"
            );
            reading.abandon(&folder);
            bench.end(&[&folder]);
        });
        let failure = match case {
            "stop" => format!("failure read_send_completion {}", libc::EINTR),
            _ => format!("failure read_prepare {}", libc::EIO),
        };
        assert_eq!(rig.failures(), [failure], "{case}");
    }
}

/// TLS closes, a doorbell still unread, under requests the session has
/// open, and the session ends without waiting for a deadline: its clock
/// never moves. With two batches open, whose cells wait on the link, it
/// reports one failure for the two. With a write open, whose table and
/// first 99 cells of data landed, it sends no FINAL and reports nothing:
/// the whole runs among those cells are in the file, and the run the
/// lane's end cut short is not.
#[test]
fn tls_eof_under_open_requests_ends_the_session() {
    let file = file();
    {
        let (rig, device) = Rig::connect(1000.);
        let s = share("port-eof-batches", &file);
        let h = s.handle;
        let bench = agent(&rig, device);
        let folder = bench.folder(CHANNEL, 64);
        let content = |offset: u64, length: usize| file[offset as usize..][..length].to_vec();
        thread::scope(|scope| {
            let server = rig.serve(scope, &s, false, true);
            let _hangup = rig.hangup();
            ring(&rig, &folder);
            let one = in_flight(&rig, &folder, 101, &six(h, 0));
            let two = Reading::open(&folder, 102, &six(h, 1_000_000));
            until("the second batch's cells", || rig.data(SERVER, 102, 0) != 0);
            rig.shared.close();
            assert_eq!(server.join().unwrap(), -1);
            assert_eq!(rig.answers(0), []);
            retire(&bench);
            for mut reading in [one, two] {
                assert_eq!(
                    reading.wait(&folder, 1, &content),
                    Err(Fault::Failed(libc::EIO))
                );
                reading.abandon(&folder);
            }
            bench.end(&[&folder]);
        });
        let lost = format!("failure read_send_completion {}", libc::ECONNRESET);
        assert_eq!(rig.failures(), [lost]);
    }
    let (rig, device) = Rig::connect(1000.);
    let s = share("port-eof-write", &file);
    let bench = agent(&rig, device);
    let folder = bench.folder(CHANNEL, 256);
    let length = 13 * MIB;
    thread::scope(|scope| {
        let server = rig.serve(scope, &s, false, true);
        let _hangup = rig.hangup();
        ring(&rig, &folder);
        // The table and 99 cells of data land, and nothing behind them.
        rig.tapped(|t| t.hold_at = Some((CLIENT, 101, 100)));
        let seat = feed(&folder, 101, s.writer, length);
        until("the held cell", || rig.tapped(|t| t.frozen));
        until("the first runs in the file", || {
            committed(&s.path, length) == 6
        });
        rig.shared.close();
        assert_eq!(server.join().unwrap(), -1);
        assert_eq!(rig.answers(0), []);
        retire(&bench);
        let answer = folder.port.answer(seat, true, &folder.pool, &|| 0);
        assert_eq!(answer, Err(libc::EIO));
        // A port that ended keeps the slots of the cells it fed.
        bench.end(&[]);
    });
    assert_eq!(rig.failures(), [""; 0]);
    let written = std::fs::read(&s.path).unwrap();
    assert_eq!(written.len(), FILE);
    let kept = 6 * RUN * PAYLOAD;
    assert!((0..kept).all(|i| written[i] == rewritten(i)));
    assert!((kept..FILE).all(|i| written[i] == pattern(i)));
}

/// A cell lost on the wire is a gap in the count of cells of the link it
/// should have landed on, which retires that link at the next cell. A
/// folder's REQUEST lost behind a batch in flight: the server's link
/// retires at the batch's ACK, and the session ends and reports one read
/// failure, EPROTO, though the port has every cell of that batch. A DATA
/// cell of a READ lost: the Agent's link retires with EPROTO, the port's
/// wait fails with EIO, as on any lane whose link the Agent lost, and the
/// server, whose cells no one takes, ends its read
/// with its TLS channel. A DATA cell of a write lost: the server's link
/// retires, and the session ends with no FINAL and reports nothing.
#[test]
fn a_lost_cell_retires_the_link_that_misses_it() {
    let file = file();
    for case in ["request", "read", "write"] {
        let (rig, device) = Rig::connect(1000.);
        let s = share(&format!("port-lost-{case}"), &file);
        let h = s.handle;
        let bench = agent(&rig, device);
        let folder = bench.folder(CHANNEL, 400);
        let content = |offset: u64, length: usize| file[offset as usize..][..length].to_vec();
        thread::scope(|scope| {
            let server = rig.serve(scope, &s, false, true);
            let _hangup = rig.hangup();
            ring(&rig, &folder);
            match case {
                "request" => {
                    rig.tapped(|t| t.lose = Some((CLIENT, REQUEST, 102, 0)));
                    let mut one = in_flight(&rig, &folder, 101, &six(h, 0));
                    let mut two = Reading::open(&folder, 102, &six(h, 1_000_000));
                    until("the lost cell", || rig.tapped(|t| t.lost == 1));
                    rig.wire.release();
                    assert_eq!(one.follow(&folder, &content).unwrap().last(), Some(&6));
                    one.close(&folder);
                    assert_eq!(server.join().unwrap(), -1);
                    assert_eq!(rig.acks(101, 0), [(6, 0)]);
                    retire(&bench);
                    assert_eq!(
                        two.wait(&folder, 1, &content),
                        Err(Fault::Failed(libc::EIO))
                    );
                    two.abandon(&folder);
                    bench.end(&[&folder]);
                }
                "read" => {
                    rig.tapped(|t| t.lose = Some((SERVER, DATA, 101, 70)));
                    let mut reading = Reading::open(&folder, 101, &read(h, 0, FILE as u64));
                    // The cell behind the lost one retires the Agent's
                    // lane, whatever the port had seen of the read.
                    assert_eq!(
                        reading.wait(&folder, 2 * GROUP as u32, &content),
                        Err(Fault::Failed(libc::EIO))
                    );
                    reading.abandon(&folder);
                    assert_eq!(folder.port.state(), LOST);
                    assert_eq!(folder.watch.error(), libc::EPROTO as u32);
                    assert_eq!(rig.acks(101, 0), []);
                    // The retired lane posts no receive again, but the
                    // receives it left still take the server's cells. Until
                    // they run out, the server can wait for its next part
                    // with nothing on its way, and its liveness check then
                    // finds it not sending. A SEND the wire holds has no
                    // receive to land in and stays there, so the server is
                    // sending when its TLS channel closes.
                    until("a server cell no one takes", || {
                        rig.wire.posted(SERVER).0 != 0
                    });
                    assert_eq!(rig.wire.posted(CLIENT).1, 0);
                    rig.close();
                    assert_eq!(server.join().unwrap(), -1);
                    bench.end(&[&folder]);
                }
                _ => {
                    rig.tapped(|t| t.lose = Some((CLIENT, DATA, 101, 70)));
                    let seat = feed(&folder, 101, s.writer, 13 * MIB);
                    assert_eq!(server.join().unwrap(), -1);
                    assert_eq!(rig.answers(0), []);
                    retire(&bench);
                    let answer = folder.port.answer(seat, true, &folder.pool, &|| 0);
                    assert_eq!(answer, Err(libc::EIO));
                    // A port that ended keeps the slots of the cells it
                    // fed.
                    bench.end(&[]);
                }
            }
            assert_eq!(rig.tapped(|t| t.lost), 1, "{case}");
        });
        let failures = rig.failures();
        match case {
            "request" => {
                let gap = format!(" {}", libc::EPROTO);
                assert!(
                    failures.len() == 1 && failures[0].ends_with(&gap),
                    "{failures:?}"
                );
            }
            "read" => {
                let lost = format!("failure read_send_completion {}", libc::ECONNRESET);
                assert_eq!(failures, [lost]);
            }
            _ => assert_eq!(failures, [""; 0]),
        }
    }
}

/// Two lanes of one striped share write one file, each on a connection of
/// its own: the auxiliary lane inside the file, then the primary past its
/// end. Each FINAL carries the generation and the attributes of its own
/// commit, so the primary's, the later one, has the higher generation and
/// the file's new length, and is the one a merge of the two keeps.
#[test]
fn two_lanes_write_one_file_and_the_latest_final_wins() {
    let file = file();
    let s = share_with("port-lanes", &file, true);
    let mut finals = Vec::new();
    for (auxiliary, at, length) in [(true, 0, MIB), (false, FILE, MIB + 17)] {
        let (rig, device) = Rig::connect(1000.);
        let bench = agent(&rig, device);
        let folder = bench.folder(CHANNEL, 64);
        thread::scope(|scope| {
            let server = rig.serve(scope, &s, auxiliary, true);
            let _hangup = rig.hangup();
            ring(&rig, &folder);
            let bytes: Vec<u8> = (at..at + length).map(rewritten).collect();
            let wrote = put(&folder, 101, s.writer, &[(at, length)], &bytes);
            assert_eq!(
                (wrote.status, wrote.refused, &wrote.rewinds),
                (0, false, &vec![]),
                "auxiliary={auxiliary}"
            );
            finals.push(Some(Response(wrote.response.expect("a write's response"))));
            bench.end(&[&folder]);
            rig.close();
            assert_eq!(server.join().unwrap(), -1);
        });
        assert_eq!(rig.failures(), [""; 0]);
    }
    let (inside, extended) = (finals[0].as_ref().unwrap(), finals[1].as_ref().unwrap());
    assert_eq!(extended.u64(32), inside.u64(32) + 1);
    assert_eq!(
        (inside.u64(48), extended.u64(48)),
        (FILE as u64, (FILE + MIB + 17) as u64)
    );
    let merged = crate::lanes::merge_finals(&finals).unwrap();
    assert_eq!(merged.0, extended.0);
    assert_eq!(s.fs.generation(), extended.u64(32));
}

/// A session's write lane serves a write as an auxiliary lane does, by the
/// primary's handle, and commits it. A READ or a BATCH is no request of a
/// write lane: the session ends the lane, with TLS still open, and sends
/// the read no cell.
#[test]
fn a_write_lane_serves_writes_and_a_read_ends_it() {
    let file = file();
    let s = share("port-write-lane", &file);
    write_lane(&s);
    let h = s.handle;
    let content = |offset: u64, length: usize| file[offset as usize..][..length].to_vec();
    for case in ["read", "batch"] {
        let (rig, device) = Rig::connect(1000.);
        let bench = agent(&rig, device);
        let folder = bench.folder(CHANNEL, 64);
        thread::scope(|scope| {
            let server = rig.serve_writer(scope, &s);
            let _hangup = rig.hangup();
            ring(&rig, &folder);
            let bytes: Vec<u8> = (0..MIB).map(rewritten).collect();
            let wrote = put(&folder, 101, s.writer, &[(0, MIB)], &bytes);
            assert_eq!(
                (wrote.status, wrote.refused, &wrote.rewinds),
                (0, false, &vec![]),
                "{case}"
            );
            let response = Response(wrote.response.expect("a write's response"));
            assert!(response.valid(101), "{case}");
            assert_eq!(std::fs::read(&s.path).unwrap()[..MIB], bytes[..], "{case}");
            let request = match case {
                "read" => read(h, 0, MIB as u64),
                _ => batch(&[(h, 0, 5000)]),
            };
            let mut reading = Reading::open(&folder, 102, &request);
            // No test closed TLS: the session ended its lane.
            assert_eq!(server.join().unwrap(), -1, "{case}");
            assert_eq!(rig.data(SERVER, 102, 0), 0, "{case}");
            retire(&bench);
            assert_eq!(
                reading.wait(&folder, 1, &content),
                Err(Fault::Failed(libc::EIO)),
                "{case}"
            );
            reading.abandon(&folder);
            bench.end(&[&folder]);
        });
        assert_eq!(rig.failures(), [""; 0], "{case}");
    }
}

/// A long session gives every slot back. Each round runs every operation
/// through the port, with a retry and a refusal of each kind, and after
/// each round every pool is as it was: the folder's whole, and the Agent's
/// and the server's link's but for their receives. A session that kept a
/// slot would show there. When the session has ended, the server's link
/// has retired with its last channel, and every slot of its pool is back.
#[test]
fn a_long_session_gives_every_slot_back() {
    let file = file();
    let (rig, device) = Rig::connect(1000.);
    let s = share("port-long", &file);
    let h = s.handle;
    let bench = agent(&rig, device);
    let folder = bench.folder(CHANNEL, 256);
    let content = |offset: u64, length: usize| file[offset as usize..][..length].to_vec();
    // Twelve entries: sixteen cells, one cell and a few bytes in turn.
    let mixed = |at: u64| {
        let lengths = [MIB as u32 - 5, 4096, 17];
        let entries: Vec<_> = (0..12)
            .map(|i| (h, at + i as u64 * 70_000, lengths[i % 3]))
            .collect();
        batch(&entries)
    };
    let registry = registry(QUICK);
    thread::scope(|scope| {
        let server = rig.serve_in(scope, registry, &s, false, true);
        let _hangup = rig.hangup();
        let key = connection::key(&s.server, Role::Primary(s.r), &route());
        let link = registry.find(&key.expect("the session's entry"), &LINK);
        let link = link.expect("the server's link");
        ring(&rig, &folder);
        let mut last = 100;
        let mut next = || {
            last += 1;
            last
        };
        for round in 0..12 {
            // Two batches side by side, the first with a damaged cell in
            // its eighth entry, and a batch the server refuses.
            let (one, two) = (next(), next());
            rig.damage(SERVER, one, 52);
            let mut first = Reading::open(&folder, one, &mixed(0));
            let mut second = Reading::open(&folder, two, &mixed(1_000_000));
            assert_eq!(second.follow(&folder, &content).unwrap().last(), Some(&72));
            assert_eq!(first.follow(&folder, &content).unwrap().last(), Some(&72));
            second.close(&folder);
            first.close(&folder);
            assert_eq!(rig.damaged(one), 52);
            let refused = Err(Fault::Refused(libc::EBADF));
            let unknown = batch(&[(999, 0, 1)]);
            assert_eq!(fetch(&folder, next(), &unknown, &content), refused);
            // A READ the server refuses, and one with a damaged cell.
            let unknown = read(999, 0, MIB as u64);
            assert_eq!(fetch(&folder, next(), &unknown, &content), refused);
            let damaged = next();
            rig.damage(SERVER, damaged, 0);
            let request = read(h, round * 4096, 4 * MIB as u64 - 1);
            fetch(&folder, damaged, &request, &content).unwrap();
            // A write of the file's own bytes whose table lands damaged,
            // and a write the server refuses.
            let (written, at) = (next(), round as usize * MIB);
            rig.damage(CLIENT, written, 0);
            let own = &file[at..at + MIB + 17];
            let wrote = put(&folder, written, s.writer, &[(at, MIB + 17)], own);
            assert_eq!(
                (wrote.status, wrote.refused, &wrote.rewinds),
                (0, false, &vec![0]),
                "{round}"
            );
            let wrote = put(&folder, next(), h, &[(0, 3 * MIB)], &file[..3 * MIB]);
            assert_eq!(
                (wrote.status, wrote.refused),
                (libc::EACCES as u32, true),
                "{round}"
            );
            // The Agent's lane holds its receives' slots and no other, the
            // folder's pool is whole, and so is the pool of the server's
            // link but for its receives.
            bench.settle();
            assert_eq!(folder.pool.free(), folder.slots as usize, "{round}");
            until("the server's slots", || {
                link.pool().free() == SERVER_SLOTS - RECEIVES
            });
        }
        bench.end(&[&folder]);
        rig.close();
        assert_eq!(server.join().unwrap(), -1);
        assert_eq!(link.retired(), Some(libc::ENOTCONN));
        assert_eq!(link.pool().free(), SERVER_SLOTS);
        assert_eq!(rig.wire.posted(SERVER), (0, 0));
    });
    assert_eq!(std::fs::read(&s.path).unwrap(), file[..]);
    assert_eq!(rig.failures(), [""; 0]);
}

/// End-to-end protocol 34 two-seat stream READ pipelining across Port, Agent,
/// and the real server_read: the Agent sends REQUEST(N+1) on the wire while
/// READ #N is still finishing, the real server admits it as a stream READ
/// successor, pre-prepares and streams its cells directly behind READ #N with
/// zero STRAY faults across seat 0 -> seat 1 -> seat 0 alternation, and
/// cancelling a pipelined READ drains FINAL(ECANCELED) cleanly.
#[test]
fn staged_stream_reads_hand_off_to_real_server_without_stray() {
    let file = file();
    let (rig, device) = Rig::connect(1000.);
    let s = share("staged-stream-reads", &file);
    let h = s.handle;
    let bench = agent(&rig, device);
    let folder = bench.folder(CHANNEL, 600);
    let content = |offset: u64, length: usize| file[offset as usize..][..length].to_vec();
    let chunk = (12 * MIB) as u64;
    thread::scope(|scope| {
        let server = rig.serve(scope, &s, false, true);
        let _hangup = rig.hangup();
        ring(&rig, &folder);

        // Open READ 201 on seat 0, stall its first server cell briefly so
        // READ 202 is guaranteed to pipeline on the wire while READ 201 is
        // still active on the server.
        let mark = rig.mark();
        let req1 = read(h, 0, chunk);
        let req2 = read(h, chunk, chunk);
        let req3 = read(h, 0, (3 * MIB) as u64);
        rig.tapped(|t| t.stall = Some((SERVER, DATA, 201, 0)));
        let mut one = Reading::open(&folder, 201, &req1);
        until("READ 201 started on server", || {
            rig.tapped(|t| t.stall.is_none())
        });
        let mut two = Reading::open(&folder, 202, &req2);
        until("REQUEST 202 pipelined ahead of ACK 201", || {
            rig.control(CLIENT, mark).contains(&(REQUEST, 202, 0, 0))
        });
        rig.wire.release();

        assert_eq!(one.follow(&folder, &content).unwrap().last(), Some(&192));
        one.close(&folder);
        // Seat 0 is now free; stage READ 203 on seat 0 while READ 202 runs on seat 1!
        let mut three = Reading::open(&folder, 203, &req3);
        assert_eq!(two.follow(&folder, &content).unwrap().last(), Some(&192));
        two.close(&folder);
        assert_eq!(three.follow(&folder, &content).unwrap().last(), Some(&48));
        three.close(&folder);
        bench.settle();

        // Protocol 34 wire control ordering: REQUEST(202) leaves BEFORE
        // ACK(201, 192), and all three reads complete cleanly.
        let control = rig.control(CLIENT, mark);
        let pos = |cell| {
            control
                .iter()
                .position(|&c| c == cell)
                .expect("control cell")
        };
        assert!(pos((REQUEST, 201, 0, 0)) < pos((REQUEST, 202, 0, 0)));
        assert!(pos((REQUEST, 202, 0, 0)) < pos((ACK, 201, 192, 0)));
        assert!(pos((REQUEST, 203, 0, 0)) < pos((ACK, 203, 48, 0)));
        assert_eq!(
            (
                rig.acks(201, mark),
                rig.acks(202, mark),
                rig.acks(203, mark)
            ),
            (vec![(192, 0)], vec![(192, 0)], vec![(48, 0)])
        );
        assert_eq!(folder.pool.free(), folder.slots as usize);

        // Cancel a pipelined seat-1 READ cleanly via Port::cancel while seat 0
        // is still active, and verify the lane keeps working with zero leaked
        // slots. The wire holds READ 204's first server cell, as it held
        // READ 201's, so REQUEST(205) is on the wire, and its CANCEL behind
        // it, while READ 204 is in flight at the server.
        let mark = rig.mark();
        rig.tapped(|t| t.stall = Some((SERVER, DATA, 204, 0)));
        let mut active = Reading::open(&folder, 204, &read(h, 0, chunk));
        until("READ 204 started on server", || {
            rig.tapped(|t| t.stall.is_none())
        });
        let staged_slots = folder.take(48);
        let staged_seat = folder
            .port
            .open(205, &read(h, chunk, (3 * MIB) as u64), &staged_slots, &|| 0)
            .unwrap();
        until("REQUEST 205 pipelined ahead of ACK 204", || {
            rig.control(CLIENT, mark).contains(&(REQUEST, 205, 0, 0))
        });
        assert_eq!(folder.port.cancel(staged_seat, &|| 0), Ok(()));
        folder.pool.give(&staged_slots);
        until("CANCEL 205 on the wire", || {
            rig.control(CLIENT, mark).contains(&(CANCEL, 205, 0, 0))
        });
        rig.wire.release();
        assert_eq!(active.follow(&folder, &content).unwrap().last(), Some(&192));
        active.close(&folder);
        until("the server's FINAL", || !rig.answers(mark).is_empty());
        bench.settle();
        assert_eq!(rig.answers(mark), [(FINAL, 0, CANCELLED, 0)]);
        assert_eq!(
            rig.control(CLIENT, mark),
            [
                (REQUEST, 204, 0, 0),
                (REQUEST, 205, 0, 0),
                (CANCEL, 205, 0, 0),
                (ACK, 204, 192, 0)
            ]
        );
        assert_eq!(folder.pool.free(), folder.slots as usize);

        bench.end(&[&folder]);
        // The port has READ 204's every cell before its closing ACK
        // leaves: the read is over once the session keeps warm.
        rig.keeping_warm();
        rig.close();
        assert_eq!(server.join().unwrap(), -1);
    });
    assert_eq!(
        rig.failures(),
        [format!("failure read_cancelled {}", libc::ECANCELED)]
    );
}

/// If a staged `REQUEST(N+1)` already left on the wire while `READ #N` was in
/// flight (protocol 34), and the Extension then declines promotion and calls
/// `Port::cancel` *after* `REQUEST(N+1)` already reached the server, the Agent
/// emits `CANCEL(N+1)`, drains the server's `FINAL(ECANCELED)` with zero
/// `STRAY` or `EPROTO` faults, leaks zero slots, and immediately serves
/// follow-up `BATCH` and `READ` requests on the same lane.
#[test]
fn cancelling_staged_read_after_wire_request_drains_cleanly_and_serves_followup() {
    let file = file();
    let (rig, device) = Rig::connect(1000.);
    let s = share("staged-cancel-after-send", &file);
    let h = s.handle;
    let bench = agent(&rig, device);
    let folder = bench.folder(CHANNEL, 600);
    let content = |offset: u64, length: usize| file[offset as usize..][..length].to_vec();
    let chunk = (12 * MIB) as u64;
    thread::scope(|scope| {
        let server = rig.serve(scope, &s, false, true);
        let _hangup = rig.hangup();
        ring(&rig, &folder);

        // Hold READ 207's first server DATA cell on the wire so READ 207 is
        // guaranteed to be actively in flight at the server when cancelled.
        // The hold is set before either read opens: the server may send
        // that cell as soon as READ 206's last one.
        rig.tapped(|t| t.stall = Some((SERVER, DATA, 207, 0)));

        // Open READ 206 on seat 0 and pre-stage READ 207 on seat 1.
        let mark = rig.mark();
        let mut active = Reading::open(&folder, 206, &read(h, 0, chunk));
        let staged_slots = folder.take(192);
        let staged_seat = folder
            .port
            .open(207, &read(h, chunk, chunk), &staged_slots, &|| 0)
            .unwrap();

        // Finish READ 206; REQUEST(207) already pipelined while READ 206 ran.
        assert_eq!(active.follow(&folder, &content).unwrap().last(), Some(&192));
        active.close(&folder);
        until("READ 207 started on server", || {
            rig.tapped(|t| t.stall.is_none())
        });

        // Decline promotion AFTER REQUEST(207) already left and server began
        // streaming READ 207: cancel seat 1, return its slots, release the
        // held server cells (testing late DATA + FINAL(ECANCELED) drain), and
        // immediately issue a BATCH (208) and a READ (209) on the same lane.
        assert_eq!(folder.port.cancel(staged_seat, &|| 0), Ok(()));
        folder.pool.give(&staged_slots);
        rig.wire.release();

        let mut follow_batch = Reading::open(&folder, 208, &six(h, 0));
        assert_eq!(
            follow_batch.follow(&folder, &content).unwrap().last(),
            Some(&6)
        );
        follow_batch.close(&folder);

        let mut follow_read = Reading::open(&folder, 209, &read(h, 0, (3 * MIB) as u64));
        assert_eq!(
            follow_read.follow(&folder, &content).unwrap().last(),
            Some(&48)
        );
        follow_read.close(&folder);
        bench.settle();

        let client_control = rig.control(CLIENT, mark);
        let req_207 = client_control
            .iter()
            .position(|&c| c == (REQUEST, 207, 0, 0))
            .expect("REQUEST 207 sent");
        let cancel_207 = client_control
            .iter()
            .position(|&c| c == (CANCEL, 207, 0, 0))
            .expect("CANCEL 207 sent");
        let req_208 = client_control
            .iter()
            .position(|&c| c == (REQUEST, 208, 0, 0))
            .expect("BATCH 208 sent");
        let req_209 = client_control
            .iter()
            .position(|&c| c == (REQUEST, 209, 0, 0))
            .expect("READ 209 sent");
        assert!(req_207 < cancel_207 && cancel_207 < req_208 && req_208 < req_209);
        assert_eq!(rig.answers(0), [(FINAL, 0, CANCELLED, 0)]);
        assert_eq!(folder.port.state(), ATTACHED);
        assert_eq!(folder.pool.free(), folder.slots as usize);

        bench.end(&[&folder]);
        // The port has READ 209's every cell before its closing ACK
        // leaves: the read is over once the session keeps warm.
        rig.keeping_warm();
        rig.close();
        assert_eq!(server.join().unwrap(), -1);
    });
    assert_eq!(
        rig.failures(),
        [format!("failure read_cancelled {}", libc::ECANCELED)]
    );
}
