//! The production operation loop on an RDMA lane, posting and polling a
//! made-up queue pair (ibv::fake). Uplink frames arrive through a scripted
//! receive queue while U is posted, each once the read frames it answers were
//! sent; read SENDs are recorded from the registered slots, and a WRITE's data
//! arrives in its data receives as the client would send it. The lane's TLS
//! channel closes once the script is spent. A hook (file_hooks) can fill the
//! file system under the lane's writes.
use super::*;
use crate::crc::checksum as crc;
use crate::{
    file_hooks::{self, Call},
    frame::DataHeader,
    ibv::{
        self,
        fake::{self, Device},
    },
    protocol::{self, ReadBatchEntry, Uplink},
    resources,
    server::connection::LaneContexts,
    server_operations,
};
use errno::{Errno, set_errno};
use std::{cell::RefCell, collections::VecDeque, ffi::c_char, os::unix::fs::MetadataExt};

const SLOT: usize = protocol::TLShareSlotBytes as usize;
const DATA: usize = 2 * 3 * SLOT;
const FRAME: usize = protocol::TLShareControlFrameBytes as usize;
const KEY: u32 = 0x0001_2345;
#[derive(Default)]
struct Script {
    slab: Vec<u8>,
    staging: Vec<u8>,
    /// Each frame, and how many read frames (data or refusal) must have been
    /// sent before it arrives, as the client receives what it answers first.
    frames: VecDeque<(Vec<u8>, usize)>,
    sent: usize,
    /// The ReadBatch preflight's injected status, one per call (0 once spent).
    inject: VecDeque<c_int>,
    tls: Vec<u8>,
    cursor: usize,
    posted: bool,
    events: Vec<String>,
    /// The WRITE in flight, the data receives the lane posted for it, and
    /// whether a downlink SEND awaits its completion.
    write: Option<Uplink>,
    receives: VecDeque<u64>,
    /// Read SENDs posted and not yet polled.
    data_sends: Vec<u64>,
    absorbed: usize,
    sending: bool,
    /// Damage this write message, this many times; fail pwrite with ENOSPC
    /// at this file offset.
    corrupt: Option<u64>,
    corruptions: u32,
    full_at: Option<u64>,
    /// The file offset of the write's one range.
    write_offset: u64,
    /// The serving Mac's fastReads setting is off; the times the lane read it.
    fast_reads_off: bool,
    fast_reads_reads: u32,
}
thread_local! {static SCRIPT: RefCell<Script> = RefCell::new(Script::default());}
fn script<R>(call: impl FnOnce(&mut Script) -> R) -> R {
    SCRIPT.with(|s| call(&mut s.borrow_mut()))
}
fn spent(s: &Script) -> bool {
    s.frames.is_empty() && s.cursor == s.tls.len()
}
/// The lane's SENDs: the downlink frame, as its uplink posts it, or a read's
/// frames, header and payload only.
unsafe extern "C" fn post_send(
    _: *mut ibv::ibv_qp,
    wr: *mut ibv::ibv_send_wr,
    _: *mut *mut ibv::ibv_send_wr,
) -> c_int {
    // SAFETY: the request the lane posted.
    let (bytes, length, key, id) = unsafe { fake::send_of(wr) };
    assert_eq!(key, KEY, "the slab's key");
    script(|s| {
        if bytes == s.slab[DATA + FRAME..].as_mut_ptr() {
            // The downlink send frame is the second control frame.
            assert_eq!(
                (length, id),
                (FRAME as u32, protocol::TLShareDownlinkWorkID as u64)
            );
            assert!(!s.sending);
            let request = s.write.expect("a write in flight").request;
            let d = protocol::downlink(&s.slab[DATA + FRAME..DATA + 2 * FRAME], request, crc)
                .expect("a valid downlink frame");
            let response = crate::response::Response(d.response);
            s.events.push(
                if d.kind as u64 == protocol::TLShareDownlinkWindowAck as u64 {
                    format!("ack {} {}", d.next, d.status)
                } else {
                    // Every data receive was consumed, and the client's next
                    // frame must find U, posted before this.
                    assert!(s.receives.is_empty() && s.posted, "U before the FINAL");
                    s.write = None;
                    format!(
                        "final {} {} {} {}",
                        d.flags,
                        d.status,
                        response.transferred(),
                        response.u64(48)
                    )
                },
            );
            s.sending = true;
            return 0;
        }
        let at = bytes.addr() - s.slab.as_ptr().addr();
        assert_eq!(at % SLOT, 0, "a data slot");
        let header = &s.slab[at..at + 64];
        let word = |o: usize| u32::from_be_bytes(header[o..o + 4].try_into().unwrap());
        let request = u64::from_be_bytes(header[8..16].try_into().unwrap());
        let sequence = u64::from_be_bytes(header[16..24].try_into().unwrap());
        assert_eq!((sequence, length), (id, 64 + word(32)));
        s.events
            .push(if word(0) as u64 == protocol::TLShareRefusalMagic as u64 {
                format!("refusal {request} {sequence} {} {}", word(32), word(36))
            } else {
                format!("data {request} {sequence} {}", word(32))
            });
        s.sent += 1;
        s.data_sends.push(id);
        0
    })
}
/// The lane's receives: U, alone, or a write's message receives, slot
/// `sequence % 3`, each at its message's length.
unsafe extern "C" fn post_recv(
    _: *mut ibv::ibv_qp,
    wr: *mut ibv::ibv_recv_wr,
    _: *mut *mut ibv::ibv_recv_wr,
) -> c_int {
    // SAFETY: the request the lane posted.
    let (bytes, length, key, id) = unsafe { fake::receive_of(wr) };
    assert_eq!(key, KEY, "the slab's key");
    script(|s| {
        if bytes == s.slab[DATA..].as_mut_ptr() {
            assert_eq!(
                (length, id),
                (FRAME as u32, protocol::TLShareUplinkWorkID as u64)
            );
            assert!(!s.posted, "a second receive in U");
            assert!(s.receives.is_empty(), "U with a write's data receives");
            if s.write.is_some() {
                s.events.push("U".into());
            }
            s.posted = true;
            return 0;
        }
        assert_eq!(bytes, s.slab[(id % 3) as usize * SLOT..].as_mut_ptr());
        let u = s.write.expect("a write in flight");
        assert_eq!(
            length as usize,
            64 + protocol::write_payload(id, u.count, u.length)
        );
        assert!(!s.posted, "a data receive behind U");
        assert!(s.receives.len() < 3, "three receives at most");
        s.receives.push_back(id);
        0
    })
}
unsafe extern "C" fn poll_cq(cq: *mut ibv::ibv_cq, limit: c_int, out: *mut ibv::ibv_wc) -> c_int {
    // SAFETY: the lane's device.
    let device = unsafe { Device::of((*cq).cq_context) };
    if ptr::eq(cq, &device.send) {
        // Every read SEND has completed by the lane's next poll, and the
        // downlink SEND by the poll after it was posted.
        return script(|s| {
            if !s.data_sends.is_empty() {
                assert!(s.data_sends.len() <= limit as usize);
                for (index, &id) in s.data_sends.iter().enumerate() {
                    // SAFETY: the lane lends `limit` records.
                    unsafe {
                        fake::complete(out, index, ibv::IBV_WC_SUCCESS, ibv::IBV_WC_SEND, id, 0)
                    };
                }
                return std::mem::take(&mut s.data_sends).len() as c_int;
            }
            if !s.sending {
                return 0;
            }
            s.sending = false;
            // SAFETY: as above.
            unsafe {
                fake::complete(
                    out,
                    0,
                    ibv::IBV_WC_SUCCESS,
                    ibv::IBV_WC_SEND,
                    protocol::TLShareDownlinkWorkID as u64,
                    0,
                )
            };
            1
        });
    }
    script(|s| {
        if let Some(sequence) = s.receives.pop_front() {
            // A write's next message lands in its receive: the table of its
            // one range, then the range's data.
            let u = s.write.expect("a write in flight");
            let length = protocol::write_payload(sequence, u.count, u.length);
            let at = (sequence % 3) as usize * SLOT;
            let data = protocol::write_data_offset(sequence);
            let range = protocol::WriteExtent {
                offset: s.write_offset,
                length: u.length,
            };
            let offset = s.write_offset + data;
            let slot = &mut s.slab[at..at + SLOT];
            if sequence == 0 {
                protocol::encode_write_extents(&[range], &mut slot[64..64 + length]);
            } else {
                for (index, byte) in slot[64..64 + length].iter_mut().enumerate() {
                    *byte = written(offset + index as u64);
                }
            }
            let mut header = DataHeader::new(u.request, sequence, data, length as u32)
                .sealed(&slot[64..64 + length]);
            if s.corrupt == Some(sequence) && s.corruptions > 0 {
                s.corruptions -= 1;
                header.checksum ^= 1;
            }
            header.encode(slot);
            s.absorbed += 1;
            // SAFETY: the lane lends at least one record.
            unsafe {
                fake::complete(
                    out,
                    0,
                    ibv::IBV_WC_SUCCESS,
                    ibv::IBV_WC_RECV,
                    sequence,
                    64 + length as u32,
                )
            };
            return 1;
        }
        // Uplink frames follow any TLS request (a doorbell) in the script.
        if !s.posted || s.cursor < s.tls.len() {
            return 0;
        }
        if s.frames.front().is_none_or(|&(_, after)| s.sent < after) {
            return 0;
        }
        let (frame, _) = s.frames.pop_front().unwrap();
        s.posted = false;
        s.slab[DATA..DATA + FRAME].copy_from_slice(&frame);
        s.events.push("frame".into());
        let u = protocol::uplink(&frame, crc).unwrap();
        if u.kind as u64 == protocol::TLShareUplinkWrite as u64 {
            s.write = Some(u);
        }
        // SAFETY: as above.
        unsafe {
            fake::complete(
                out,
                0,
                ibv::IBV_WC_SUCCESS,
                ibv::IBV_WC_RECV,
                protocol::TLShareUplinkWorkID as u64,
                FRAME as u32,
            )
        };
        1
    })
}
unsafe extern "C" fn tls_read(_: *mut c_void, out: *mut u8, count: usize, _: f64) -> c_int {
    script(|s| {
        let Some(bytes) = s.tls.get(s.cursor..s.cursor + count) else {
            return libc::EIO;
        };
        // SAFETY: the engine lends `count` writable bytes.
        unsafe { ptr::copy_nonoverlapping(bytes.as_ptr(), out, count) };
        s.cursor += count;
        0
    })
}
unsafe extern "C" fn tls_write(_: *mut c_void, _: *const u8, _: usize, _: f64) -> c_int {
    script(|s| s.events.push("response".into()));
    0
}
unsafe extern "C" fn no_wait(_: *mut c_void) -> c_int {
    unreachable!("an RDMA lane waits through its uplink")
}
unsafe extern "C" fn readable(_: *mut c_void, _: c_int) -> c_int {
    script(|s| {
        if s.cursor < s.tls.len() {
            1
        } else if spent(s) {
            s.events.push("closed".into());
            -1
        } else {
            0
        }
    })
}
unsafe extern "C" fn closed(_: *mut c_void) -> c_int {
    script(|s| if spent(s) { libc::ECONNRESET } else { 0 })
}
unsafe extern "C" fn stopped(_: *mut c_void) -> bool {
    false
}
unsafe extern "C" fn fixed_clock() -> f64 {
    100.
}
unsafe extern "C" fn failure(_: *mut c_void, _: *const c_char, error: c_int, _: u64) {
    script(|s| s.events.push(format!("failure {error}")));
}
unsafe extern "C" fn read_profile(_: *mut c_void, length: u64, entries: u32) {
    script(|s| s.events.push(format!("profile {length} {entries}")));
}
unsafe extern "C" fn injection(_: *mut c_void, operation: u32) -> c_int {
    if operation as u64 != protocol::TLShareOperationReadBatch as u64 {
        return 0;
    }
    script(|s| s.inject.pop_front().unwrap_or(0))
}
unsafe extern "C" fn finish(_: *mut c_void, _: f64) -> c_int {
    panic!("RDMA operation streams must not use TCP terminal completion")
}
unsafe extern "C" fn fast_reads(_: *mut c_void) -> bool {
    script(|s| {
        s.fast_reads_reads += 1;
        !s.fast_reads_off
    })
}
static OPERATIONS: server_operations::Io = server_operations::Io {
    read: tls_read,
    write: tls_write,
    finish,
    wait: no_wait,
    readable,
    closed,
    stopped,
    clock: fixed_clock,
    read_failure: failure,
    read_profile,
    injected_status: injection,
    fast_reads,
};
// A write's data, as the client sends it behind its WRITE frame.
fn written(offset: u64) -> u8 {
    (offset * 7 + offset / 251) as u8
}
/// A pwrite of the share's file, which fills at `full_at` (ENOSPC). Other
/// failures read as EIO.
fn file_pwrite(fd: c_int, b: *const u8, n: usize, offset: u64) -> isize {
    let full = script(|s| s.full_at);
    let n = match full {
        Some(at) if offset + n as u64 > at => (at.saturating_sub(offset)) as usize,
        _ => n,
    };
    if n == 0 {
        set_errno(Errno(libc::ENOSPC));
        return -1;
    }
    // SAFETY: the engine lends `n` initialized payload bytes.
    let count = unsafe { file_hooks::system_pwrite(fd, b, n, offset) };
    if count < 0 {
        set_errno(Errno(libc::EIO));
    }
    count
}
fn uplink(u: Uplink) -> Vec<u8> {
    let mut frame = [0; FRAME];
    protocol::encode_uplink(&u, &mut frame, crc);
    frame.to_vec()
}
fn batch(sequence: u64, request: u64, entries: &[ReadBatchEntry]) -> Uplink {
    let mut u = Uplink {
        kind: protocol::TLShareUplinkBatch,
        sequence,
        request,
        count: entries.len(),
        ..Uplink::default()
    };
    u.entries[..entries.len()].copy_from_slice(entries);
    u
}
fn ack(sequence: u64, id: u64, next: u64) -> Uplink {
    Uplink {
        kind: protocol::TLShareUplinkReadAck,
        sequence,
        ack_request: id,
        ack_next: next,
        ..Uplink::default()
    }
}
fn doorbell(operation: u64) -> Vec<u8> {
    let mut bytes = vec![0; 72];
    bytes[0..4].copy_from_slice(&(protocol::TLShareRequestMagic as u32).to_be_bytes());
    bytes[4..8].copy_from_slice(&(protocol::TLShareProtocolVersion as u32).to_be_bytes());
    bytes[8..12].copy_from_slice(&(operation as u32).to_be_bytes());
    bytes[16..24].copy_from_slice(&5u64.to_be_bytes());
    bytes
}
struct Share {
    server: Arc<Server>,
    r: Reference,
    fs: Arc<filesystem::Session>,
    handle: u64,
    writer: u64,
    path: std::path::PathBuf,
    page: std::ffi::CString,
}
impl Drop for Share {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
        let _ = std::fs::remove_file(self.page.to_str().unwrap());
    }
}
/// The bytes the server's page counted: (read, written).
fn counted(share: &Share) -> (u64, u64) {
    let page = share.server.telemetry.as_ref().unwrap().pointer();
    let (mut session, mut read, mut written) = ([0; 16], 0, 0);
    // SAFETY: the server's live page and writable outputs.
    let snapshot =
        unsafe { crate::telemetry::snapshot(page, &mut session, &mut read, &mut written) };
    assert!(snapshot);
    (read, written)
}
fn share(name: &str) -> Share {
    let page = format!(
        "/private/tmp/rotorfs-uplink-{}-{name}.page",
        std::process::id()
    );
    let _ = std::fs::remove_file(&page);
    let page = std::ffi::CString::new(page).unwrap();
    let server = server_with_page(Some(crate::telemetry::Writer::create(&page).unwrap()));
    let r = prepare(&server, false, true);
    let fs = {
        let mut state = server.lock();
        let e = state.resolve_mut(r).unwrap();
        e.connected = true;
        e.session.filesystem.clone().unwrap()
    };
    let name = format!("rotorfs-uplink-{}-{name}", std::process::id());
    let path = std::path::Path::new("/private/tmp").join(&name);
    std::fs::write(&path, (0..8192).map(|i| i as u8).collect::<Vec<_>>()).unwrap();
    let (handle, _) = fs
        .open_handle(name.as_bytes(), protocol::TLShareRequestFlagOpenRead as u32)
        .unwrap();
    let modes = protocol::TLShareRequestFlagOpenRead | protocol::TLShareRequestFlagOpenWrite;
    let (writer, _) = fs.open_handle(name.as_bytes(), modes as u32).unwrap();
    Share {
        server,
        r,
        fs,
        handle,
        writer,
        path,
        page,
    }
}
/// Runs the lane over `frames` (and TLS bytes first) until the script is
/// spent and TLS closes; returns the loop's result and what it did.
fn run(share: &Share, tls: Vec<u8>, frames: Vec<Uplink>) -> (c_int, Vec<String>, bool) {
    serve(share, tls, frames, true, |_| {})
}
/// As run(), each frame arriving once that many read frames were sent.
fn run_gated(share: &Share, frames: Vec<(Uplink, usize)>) -> (c_int, Vec<String>, bool) {
    serve_gated(share, vec![], frames, true, |_| {})
}
/// The read frames a READ_ACK of a request that this script sent answers:
/// every frame sent before it.
fn gates(frames: Vec<Uplink>) -> Vec<(Uplink, usize)> {
    let mut requested = Vec::new();
    let mut sent = 0;
    frames
        .into_iter()
        .map(|u| {
            let kind = u.kind;
            if kind == protocol::TLShareUplinkBatch || kind == protocol::TLShareUplinkRead {
                requested.push(u.request);
            }
            if kind == protocol::TLShareUplinkReadAck && requested.contains(&u.ack_request) {
                sent += u.ack_next as usize;
                return (u, sent);
            }
            (u, 0)
        })
        .collect()
}
fn serve(
    share: &Share,
    tls: Vec<u8>,
    frames: Vec<Uplink>,
    writable: bool,
    setup: impl FnOnce(&mut Script),
) -> (c_int, Vec<String>, bool) {
    serve_gated(share, tls, gates(frames), writable, setup)
}
fn serve_gated(
    share: &Share,
    tls: Vec<u8>,
    frames: Vec<(Uplink, usize)>,
    writable: bool,
    setup: impl FnOnce(&mut Script),
) -> (c_int, Vec<String>, bool) {
    SCRIPT.with(|s| {
        let mut script = Script {
            slab: vec![0; DATA + 2 * FRAME],
            staging: vec![0; 3 * protocol::TLSharePayloadBytes as usize],
            frames: frames
                .into_iter()
                .map(|(u, after)| (uplink(u), after))
                .collect(),
            tls,
            ..Script::default()
        };
        setup(&mut script);
        *s.borrow_mut() = script;
    });
    // The share's file, whose pwrites the hook claims on this thread.
    let file = std::fs::metadata(&share.path).unwrap();
    let identity = (file.dev(), file.ino());
    let _hook = file_hooks::install(move |call| match *call {
        Call::Write {
            fd,
            bytes,
            count,
            offset,
        } if file_hooks::identity(fd) == Some(identity) => {
            Some(file_pwrite(fd, bytes, count, offset))
        }
        _ => None,
    });
    let mut device = Device::new(post_send, post_recv, poll_cq, KEY);
    let (slab, staging) = script(|s| (s.slab.as_mut_ptr(), s.staging.as_mut_ptr()));
    let view = resources::Resources {
        staging: staging.cast(),
        staging_bytes: 3 * protocol::TLSharePayloadBytes as usize,
        ..device.view(slab, DATA + 2 * FRAME, DATA)
    };
    let transport = projection(ptr::null_mut(), &OPERATIONS);
    // SAFETY: the device's live memory region and fence, and the static
    // operation table.
    let lane = unsafe { LaneContexts::new(&view, &transport, &device.fence, 0, 0) };
    let verbs = lane.verbs();
    // SAFETY: the script's slab outlives the lane; U is posted as after a proof.
    unsafe { crate::server_uplink::post(&verbs) }.unwrap();
    let context = server_operations::Context {
        native: transport.native,
        io: transport.operations,
        read: &lane.read,
        write: &lane.write,
        verbs: &verbs,
        timeout: 10.,
        writable,
        bulk_tcp: false,
        auxiliary: false,
        lanes: 0,
        lane: 0,
    };
    // SAFETY: every table, context and slab stays live through this loop.
    let result = unsafe {
        server_operations::run(&context, &share.fs, &share.server, Role::Primary(share.r))
    };
    script(|s| (result, std::mem::take(&mut s.events), s.posted))
}
fn entry(handle: u64, offset: u64, length: u32) -> ReadBatchEntry {
    ReadBatchEntry {
        handle,
        offset,
        length,
    }
}

#[test]
fn read_refusal_returns_to_idle_except_eacces() {
    let s = share("refusal");
    // An unknown handle is refused into the client's one receive, and the
    // lane goes back to idle with U posted: TLS closing ends it there.
    let (result, events, posted) = run(&s, vec![], vec![batch(1, 7, &[entry(999, 0, 4096)])]);
    assert_eq!(result, -1);
    assert_eq!(
        events,
        [
            "frame",
            &format!("refusal 7 0 4096 {}", libc::EBADF),
            "closed"
        ]
    );
    assert!(posted);
    // A READ past EOF fills its first group, three whole-payload messages.
    let read = Uplink {
        kind: protocol::TLShareUplinkRead,
        sequence: 1,
        request: 9,
        handle: s.handle,
        offset: 4096,
        length: 5 * protocol::TLSharePayloadBytes as u64 / 2,
        ..Uplink::default()
    };
    let (_, events, _) = run(&s, vec![], vec![read]);
    let p = protocol::TLSharePayloadBytes as u64;
    assert_eq!(
        events,
        [
            "frame".to_string(),
            format!("refusal 9 0 {p} {}", libc::EIO),
            format!("refusal 9 1 {p} {}", libc::EIO),
            format!("refusal 9 2 {} {}", p / 2, libc::EIO),
            "closed".to_string(),
        ]
    );
    // Revoked admission is refused too, and then ends the lane at once.
    s.server.lock().resolve_mut(s.r).unwrap().connected = false;
    let entries = [
        entry(s.handle, 0, 1),
        entry(s.handle, 1, 2),
        entry(s.handle, 3, 3),
        entry(s.handle, 6, 4),
    ];
    let (result, events, _) = run(&s, vec![], vec![batch(1, 7, &entries)]);
    assert_eq!(result, -1);
    assert_eq!(
        events,
        (1..=3)
            .map(|n| format!("refusal 7 {} {n} {}", n - 1, libc::EACCES))
            .fold(vec!["frame".to_string()], |mut all, e| {
                all.push(e);
                all
            })
    );
}

/// A BATCH sent behind the request `follows`, while it is in flight.
fn successor(sequence: u64, request: u64, follows: u64, entries: &[ReadBatchEntry]) -> Uplink {
    Uplink {
        ack_request: follows,
        ..batch(sequence, request, entries)
    }
}
fn nack(sequence: u64, id: u64, next: u64) -> Uplink {
    Uplink {
        ack_status: libc::EBADMSG as u32,
        ..ack(sequence, id, next)
    }
}
/// What the lane sent and reported, without when frames arrived.
fn effects(events: &[String]) -> Vec<&str> {
    events
        .iter()
        .map(String::as_str)
        .filter(|e| *e != "frame")
        .collect()
}

#[test]
fn successor_batches_are_served_without_returning_to_idle() {
    let s = share("chain");
    let (h, ebadf, eio) = (s.handle, libc::EBADF, libc::EIO);
    // A successor taken while its predecessor is in flight: its frames follow
    // the predecessor's, and both finish before the lane is idle again.
    let (result, events, posted) = run_gated(
        &s,
        vec![
            (batch(1, 7, &[entry(h, 0, 4096), entry(h, 1, 2)]), 0),
            (successor(2, 8, 7, &[entry(h, 4096, 100)]), 1),
            (ack(3, 7, 2), 2),
            (ack(4, 8, 1), 3),
        ],
    );
    assert_eq!(result, -1);
    assert_eq!(
        effects(&events),
        [
            "data 7 0 4096",
            "data 7 1 2",
            "data 8 0 100",
            "profile 4098 2",
            "profile 100 1",
            "closed"
        ]
    );
    assert_eq!(events.iter().filter(|e| *e == "frame").count(), 4);
    assert!(posted);
    // The predecessor fails verification with its successor sent: the
    // successor's first group still goes, then the suffix, and the client's
    // resend under a new ID becomes the next transaction.
    let (_, events, _) = run_gated(
        &s,
        vec![
            (batch(1, 7, &[entry(h, 0, 4096), entry(h, 1, 2)]), 0),
            (successor(2, 8, 7, &[entry(h, 4096, 100)]), 1),
            (nack(3, 7, 1), 3),
            (successor(4, 9, 7, &[entry(h, 4096, 100)]), 4),
            (ack(5, 7, 2), 4),
            (ack(6, 9, 1), 5),
        ],
    );
    assert_eq!(
        effects(&events),
        [
            "data 7 0 4096",
            "data 7 1 2",
            "data 8 0 100",
            "data 7 1 2",
            "data 9 0 100",
            "profile 4098 2",
            "profile 100 1",
            "closed"
        ]
    );
    // A refused successor (an unknown handle, or past the lane-local end):
    // its refusal frames take its place, the predecessor finishes, and the
    // lane is idle again: it serves the next batch.
    for (refused, status) in [(entry(999, 0, 4096), ebadf), (entry(h, 8190, 3), eio)] {
        let (result, events, _) = run_gated(
            &s,
            vec![
                (batch(1, 7, &[entry(h, 0, 10)]), 0),
                (successor(2, 8, 7, &[refused]), 1),
                (ack(3, 7, 1), 1),
                (batch(4, 9, &[entry(h, 5, 10)]), 2),
                (ack(5, 9, 1), 3),
            ],
        );
        assert_eq!(result, -1);
        assert_eq!(
            effects(&events),
            [
                "data 7 0 10".to_string(),
                format!("refusal 8 0 {} {status}", refused.length),
                "profile 10 1".to_string(),
                "data 9 0 10".to_string(),
                "profile 10 1".to_string(),
                "closed".to_string()
            ]
        );
    }
    // A successor refused for revoked admission ends the lane once the
    // predecessor's ACK was consumed.
    let (result, events, _) = serve_gated(
        &s,
        vec![],
        vec![
            (batch(1, 7, &[entry(h, 0, 10)]), 0),
            (successor(2, 8, 7, &[entry(h, 10, 13)]), 1),
            (ack(3, 7, 1), 1),
            (batch(4, 9, &[entry(h, 5, 10)]), 2),
        ],
        true,
        |script| script.inject = [0, libc::EACCES].into(),
    );
    assert_eq!(result, -1);
    assert_eq!(
        effects(&events),
        [
            "data 7 0 10".to_string(),
            format!("refusal 8 0 13 {}", libc::EACCES),
            "profile 10 1".to_string(),
        ]
    );
    // A BATCH that names a predecessor at an idle lane: the client and the
    // lane disagree about the frames' order.
    let (result, events, _) = run_gated(&s, vec![(successor(1, 7, 5, &[entry(h, 0, 10)]), 0)]);
    assert_eq!((result, events), (-1, vec!["frame".to_string()]));
    // The page counts what the profile does: each finished transaction once.
    assert_eq!(counted(&s), (2 * 4198 + 2 * 20 + 10, 0));
}

#[test]
fn rdma_lane_answers_doorbells_and_ends_on_tls_transfers_and_stray_frames() {
    let s = share("doorbell");
    // A doorbell has no reply; the lane then serves the frame behind it.
    let (_, events, _) = run(
        &s,
        doorbell(protocol::TLShareOperationDoorbell as u64),
        vec![batch(1, 7, &[entry(s.handle, 0, 10)]), ack(2, 7, 1)],
    );
    assert_eq!(
        events,
        ["frame", "data 7 0 10", "frame", "profile 10 1", "closed"]
    );
    assert_eq!(counted(&s), (10, 0));
    // TLS Read, Write and ReadBatch end the lane before any body or reply.
    for operation in [
        protocol::TLShareOperationRead,
        protocol::TLShareOperationWrite,
        protocol::TLShareOperationReadBatch,
    ] {
        let mut request = doorbell(operation as u64);
        request[24..32].copy_from_slice(&s.handle.to_be_bytes());
        request[48..56].copy_from_slice(&1u64.to_be_bytes());
        request.extend_from_slice(&[0xff; 25]);
        let (result, events, _) = run(&s, request, vec![]);
        assert_eq!((result, events.len()), (-1, 0), "op {operation}");
        assert_eq!(script(|s| s.cursor), 72);
    }
    // An ACK outside a transaction ends the lane.
    let (result, events, posted) = run(&s, vec![], vec![ack(1, 7, 1)]);
    assert_eq!(
        (result, events, posted),
        (-1, vec!["frame".to_string()], true)
    );
}

#[test]
fn rdma_lane_reads_fast_reads_as_it_takes_a_read() {
    let s = share("fast-reads");
    let h = s.handle;
    // A write is no read: the setting is not read.
    let (result, events, _) = run(&s, vec![], vec![write_frame(1, 8, s.writer, 10)]);
    assert_eq!(result, -1);
    assert!(events.iter().any(|e| e.starts_with("final 0 0 10")));
    assert_eq!(counted(&s), (0, 10));
    assert_eq!(script(|s| s.fast_reads_reads), 0);
    // The idle lane reads it as it takes a read, before the request's
    // checks, so a refused batch reads it too.
    let (result, events, _) = run(&s, vec![], vec![batch(1, 7, &[entry(999, 0, 4096)])]);
    assert_eq!(result, -1);
    assert!(events.contains(&format!("refusal 7 0 4096 {}", libc::EBADF)));
    assert_eq!(script(|s| s.fast_reads_reads), 1);
    // A read transaction keeps the value for its successor and, within the
    // second (this clock stands still), the lane keeps it for the next
    // transaction it takes. Off, the frames are the same.
    let (result, events, _) = serve_gated(
        &s,
        vec![],
        vec![
            (batch(1, 7, &[entry(h, 0, 4096), entry(h, 1, 2)]), 0),
            (successor(2, 8, 7, &[entry(h, 4096, 100)]), 1),
            (ack(3, 7, 2), 2),
            (ack(4, 8, 1), 3),
            (batch(5, 9, &[entry(h, 5, 10)]), 3),
            (ack(6, 9, 1), 4),
        ],
        true,
        |script| script.fast_reads_off = true,
    );
    assert_eq!(result, -1);
    assert_eq!(
        effects(&events),
        [
            "data 7 0 4096",
            "data 7 1 2",
            "data 8 0 100",
            "profile 4098 2",
            "profile 100 1",
            "data 9 0 10",
            "profile 10 1",
            "closed"
        ]
    );
    assert_eq!(script(|s| s.fast_reads_reads), 1);
    assert_eq!(counted(&s), (4208, 10));
}

/// A WRITE of one range of `length` bytes, at the script's write_offset.
fn write_frame(sequence: u64, request: u64, handle: u64, length: u64) -> Uplink {
    Uplink {
        kind: protocol::TLShareUplinkWrite,
        sequence,
        request,
        handle,
        count: 1,
        length,
        ..Uplink::default()
    }
}

#[test]
fn uplink_write_drains_its_data_and_reposts_u_before_its_final() {
    let s = share("write");
    let p = protocol::TLSharePayloadBytes as u64;
    let length = 13 * p - 7;
    // Two windows, a damaged message resent inside the first: U stays
    // unposted until the last data receive is consumed, and the FINAL follows
    // its repost with the commit's attributes.
    let (result, events, posted) = serve(
        &s,
        vec![],
        vec![write_frame(1, 7, s.writer, length)],
        true,
        |script| {
            script.write_offset = 3;
            script.corrupt = Some(2);
            script.corruptions = 1;
        },
    );
    assert_eq!(result, -1);
    assert_eq!(
        events,
        [
            "frame".to_string(),
            format!("ack 2 {}", libc::EBADMSG),
            "ack 12 0".to_string(),
            "U".to_string(),
            format!("final 0 0 {length} {}", 3 + length),
            "closed".to_string(),
        ]
    );
    assert!(posted);
    // Only a completely successful write is counted, once.
    assert_eq!(counted(&s), (0, length));
    let file = std::fs::read(&s.path).unwrap();
    assert_eq!(file.len() as u64, 3 + length);
    assert!((3..3 + length).all(|at| file[at as usize] == written(at)));
    // A file error mid-window drains the window, answers with the prefix,
    // and the lane goes on to serve the next frame.
    let (_, events, _) = serve(
        &s,
        vec![],
        vec![
            write_frame(1, 7, s.writer, 2 * p),
            batch(2, 8, &[entry(s.handle, 0, 10)]),
            ack(3, 8, 1),
        ],
        true,
        |script| script.full_at = Some(p + 5),
    );
    assert_eq!(
        events,
        [
            "frame".to_string(),
            "U".to_string(),
            format!("final 0 {} {} {}", libc::ENOSPC, p + 5, 3 + length),
            "frame".to_string(),
            "data 8 0 10".to_string(),
            "frame".to_string(),
            "profile 10 1".to_string(),
            "closed".to_string(),
        ]
    );
    // A spent retry budget answers EBADMSG and ends the lane at once.
    let (result, events, _) = serve(
        &s,
        vec![],
        vec![write_frame(1, 7, s.writer, 1)],
        true,
        |script| {
            script.corrupt = Some(0);
            script.corruptions = u32::MAX;
        },
    );
    assert_eq!(result, -1);
    let retry = format!("ack 0 {}", libc::EBADMSG);
    let mut expected = vec!["frame".to_string()];
    expected.extend(std::iter::repeat_n(
        retry,
        protocol::TLShareMaximumRetries as usize,
    ));
    expected.extend(["U".to_string(), format!("final 0 {} 0 0", libc::EBADMSG)]);
    assert_eq!(events, expected);
    // Neither failed write counts; the read between them does.
    assert_eq!(counted(&s), (10, length));
}

#[test]
fn refused_uplink_writes_absorb_the_first_window_and_the_lane_goes_on() {
    let s = share("refused");
    let p = protocol::TLSharePayloadBytes as u64;
    // A read-only handle (EACCES) and a read-only share (EROFS); the refusal
    // is sent after exactly the client's first window drained, with U
    // reposted, and the lane then serves a batch.
    for (handle, writable, error) in [
        (s.handle, true, libc::EACCES),
        (s.writer, false, libc::EROFS),
    ] {
        for messages in [1, 12, 13, 64] {
            let (result, events, _) = serve(
                &s,
                vec![],
                vec![
                    write_frame(1, 7, handle, messages * p - 1),
                    batch(2, 8, &[entry(s.handle, 0, 10)]),
                    ack(3, 8, 1),
                ],
                writable,
                |_| {},
            );
            assert_eq!(result, -1);
            assert_eq!(
                events,
                [
                    "frame".to_string(),
                    "U".to_string(),
                    format!("final {} {error} 0 0", protocol::TLShareDownlinkRefused),
                    "frame".to_string(),
                    "data 8 0 10".to_string(),
                    "frame".to_string(),
                    "profile 10 1".to_string(),
                    "closed".to_string(),
                ]
            );
            // The table and the data.
            assert_eq!(
                script(|s| s.absorbed) as u64,
                (messages + 1).min(protocol::TLShareWindowMessages as u64)
            );
        }
    }
    // Nothing was written, and only the batches were read.
    assert_eq!(counted(&s), (8 * 10, 0));
    assert!(
        std::fs::read(&s.path)
            .unwrap()
            .iter()
            .enumerate()
            .all(|(at, &b)| b == at as u8)
    );
}
