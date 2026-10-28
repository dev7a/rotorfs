//! Independent wire and deterministic DMA oracle for arbitrary-entry reads.
use super::*;
use crate::crc::checksum as crc;
use crate::protocol;
use crate::{
    client::ClientContext,
    control::Control,
    control_hooks::{self, Peer},
};
use std::{
    cell::UnsafeCell,
    collections::BTreeMap,
    ptr,
    sync::{Arc, Mutex},
};
const ORDER: [u32; 12] = [23, 1, 21, 3, 19, 5, 17, 7, 15, 9, 13, 11];
fn pattern(handle: u64, offset: u64) -> u8 {
    // Mix every offset bit before truncation so aligned, distant ranges of the
    // same handle cannot share a short repeating payload pattern.
    let mut value = offset ^ handle.rotate_left(29);
    value = (value ^ (value >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    value = (value ^ (value >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    (value ^ (value >> 31)) as u8
}
/// A payload and its complement.
type Payload = Arc<[Vec<u8>; 2]>;
/// An entry's payload, derived once per distinct range for the whole test
/// binary: the oracle fills, seeds and checks whole ranges.
fn payload(entry: &ReadBatchEntry) -> Payload {
    static PAYLOADS: Mutex<BTreeMap<(u64, u64, u32), Payload>> = Mutex::new(BTreeMap::new());
    let mut payloads = PAYLOADS.lock().unwrap_or_else(|e| e.into_inner());
    let cached = payloads
        .entry((entry.handle, entry.offset, entry.length))
        .or_insert_with(|| {
            let bytes: Vec<u8> = (0..entry.length as u64)
                .map(|at| pattern(entry.handle, entry.offset + at))
                .collect();
            let complement = bytes.iter().map(|byte| !byte).collect();
            Arc::new([bytes, complement])
        });
    Arc::clone(cached)
}
/// Whether every byte still holds the slab's 0xa5 fill.
fn untouched(bytes: &[u8]) -> bool {
    const FILL: [u8; 4096] = [0xa5; 4096];
    bytes
        .chunks(FILL.len())
        .all(|chunk| chunk == &FILL[..chunk.len()])
}
#[derive(Default)]
struct Fixture {
    /// The transaction's request ID: 123, until an absorb gives it another.
    id: u64,
    phases: BatchPhases,
    control: Option<Box<Control>>,
    slab: Vec<u8>,
    entries: Vec<ReadBatchEntry>,
    posted: Vec<(usize, u32)>,
    posts: usize,
    polls: usize,
    acks: Vec<(u64, u32)>,
    // Every uplink frame, in order; `requests` counts the BATCH frames.
    frames: Vec<Uplink>,
    requests: usize,
    corrupt: Option<usize>,
    corrupt_left: u32,
    fault: u32,
    post_error: Option<usize>,
    poll_error: bool,
    ack_error: bool,
    request_error: bool,
    // The server refuses the batch with this status: its first group gets
    // refusal frames; `refusal_fault` damages frame zero's header.
    refusal: u32,
    refusal_fault: u32,
    progress_returns: std::collections::VecDeque<usize>,
    // A waiting poll takes one completion per native poll, until its wait is
    // met, the group's last frame last and the others in reverse (1, 0, 2):
    // a wait for fewer than all of a group leaves its last frame pending.
    trickle: bool,
    // Caller outputs start as the payload's complement; `held` of them (all by
    // default) are lent to the engine. `waits`/`acked` record how many were
    // already copied at each waited group and at each ACK.
    outputs: Vec<Vec<u8>>,
    held: Option<usize>,
    null_output: bool,
    waits: Vec<(u64, usize)>,
    acked: Vec<usize>,
    // Split mode sends the transaction as the successor of request 77 with
    // this many of that one's frames left to land (None: standalone), as an
    // early successor does; its first group is then posted separately.
    follows: Option<usize>,
    // The refusal early progress recorded for the successor's owner.
    early_refusal: c_int,
    // Each delivery: its entries and the ACKs sent before it. `scribble`
    // then overwrites the delivered frames, which nothing may copy again.
    delivered: Vec<(usize, usize, usize)>,
    scribble: bool,
}
fn copied(f: &Fixture) -> usize {
    let mut count = 0;
    for (index, (entry, output)) in f.entries.iter().zip(&f.outputs).enumerate() {
        let last = output.len() - 1;
        let first = pattern(entry.handle, entry.offset);
        let end = pattern(entry.handle, entry.offset + last as u64);
        if (output[0], output[last]) == (first, end) {
            assert_eq!(count, index, "copies form a verified prefix");
            count += 1;
        } else {
            assert_eq!((output[0], output[last]), (!first, !end), "entry {index}");
        }
    }
    count
}
struct Harness(UnsafeCell<Fixture>);
impl Harness {
    fn new(count: usize) -> Self {
        // A made-up descriptor whose peer refuses any use.
        let control = crate::control::create(control_hooks::open(PEER)).unwrap();
        Self(UnsafeCell::new(Fixture {
            id: 123,
            control: Some(control),
            slab: vec![0xa5; 24 * 3 * protocol::TLShareSlotBytes as usize],
            entries: (0..count)
                .map(|i| ReadBatchEntry {
                    handle: 101 + (i as u64 % 3),
                    offset: (i as u64 * 1729 + 71) * 4096,
                    length: [1, 4096, 16384, 1048576][i % 4],
                })
                .collect(),
            ..Fixture::default()
        }))
    }
    fn state<R>(&self, f: impl FnOnce(&mut Fixture) -> R) -> R {
        // SAFETY: single-threaded fixture; no borrow crosses a reentrant callback.
        f(unsafe { &mut *self.0.get() })
    }
    fn run(&self) -> c_int {
        self.run_mode(false)
    }
    fn run_mode(&self, split: bool) -> c_int {
        self.run_with_progress(split, 0)
    }
    fn run_with_progress(&self, split: bool, early_attempts: usize) -> c_int {
        self.run_with_successor(split, early_attempts, &mut ())
    }
    /// The engine's context over this fixture, its entries, and outputs that
    /// start as the payload's complement.
    fn lend(&self) -> (ReadContext, Vec<ReadBatchEntry>, Vec<*mut u8>) {
        self.state(|f| {
            f.outputs = f.entries.iter().map(|e| payload(e)[1].clone()).collect();
            let mut outputs: Vec<_> = f.outputs.iter_mut().map(|o| o.as_mut_ptr()).collect();
            outputs.resize(f.held.unwrap_or(f.entries.len()), ptr::dangling_mut());
            if f.null_output {
                outputs[0] = ptr::null_mut();
            }
            (
                ReadContext {
                    control: ClientContext {
                        control: ptr::from_ref(f.control.as_deref().unwrap()),
                    },
                    slab: f.slab.as_mut_ptr(),
                    slab_bytes: f.slab.len(),
                    slot_bytes: protocol::TLShareSlotBytes as u32,
                    maximum_retries: 3,
                },
                f.entries.clone(),
                outputs,
            )
        })
    }
    fn run_with_successor(
        &self,
        split: bool,
        early_attempts: usize,
        successor: &mut dyn Successor,
    ) -> c_int {
        let (context, entries, outputs) = self.lend();
        let mut phases = BatchPhases::default();
        // SAFETY: distinct banks/slab/control live through synchronous callbacks;
        // fake successful polls initialize precisely their posted frame payloads.
        let code = if split {
            let mut pending = Pending {
                id: 123,
                entries: entries.clone(),
                banks: ORDER,
                phases: BatchPhases::default(),
                received: 0,
                receive: crate::verbs::ReceiveProgress::default(),
                sent: false,
                posted: false,
                refusal: 0,
            };
            let follows = self.state(|f| f.follows);
            let code = match follows {
                Some(remaining) => {
                    // SAFETY: retained fixture owns all banks across the split calls.
                    let code = unsafe { request(&context, self, &mut pending, 77, remaining) };
                    if remaining > 0 {
                        // Sent behind request 77, it posts nothing until that
                        // one's final group retired.
                        self.state(|f| assert_eq!((f.requests, f.posts), (1, 0)));
                        // SAFETY: as above; an unposted successor refuses CQ work.
                        unsafe {
                            assert_eq!(progress(&context, self, &mut pending), libc::EINVAL);
                            assert_eq!(
                                finish(&context, self, &mut pending, &outputs, &mut (), &mut ()),
                                libc::EINVAL
                            );
                        }
                        self.state(|f| assert_eq!((f.polls, f.frames.len()), (0, 1)));
                        if code == 0 {
                            // SAFETY: as above.
                            unsafe { post_first(&context, self, &mut pending) }
                        } else {
                            code
                        }
                    } else {
                        code
                    }
                }
                // SAFETY: retained fixture owns all banks across the split calls.
                None => unsafe { submit(&context, self, &mut pending) },
            };
            if code == 0 {
                // SAFETY: as above; posting twice would post a second group,
                // and a sent request is never sent again.
                unsafe {
                    assert_eq!(post_first(&context, self, &mut pending), libc::EINVAL);
                    assert_eq!(request(&context, self, &mut pending, 77, 0), libc::EINVAL);
                }
            }
            self.state(|f| {
                assert_eq!(f.polls, 0);
                assert!(f.acks.is_empty());
                assert!(untouched(&f.slab));
                assert_eq!(copied(f), 0);
                if code == 0 {
                    assert_eq!(f.requests, 1);
                    assert_eq!(f.posts, entries.len().min(3));
                }
            });
            let mut code = code;
            for _ in 0..early_attempts {
                if code != 0 {
                    break;
                }
                // SAFETY: same lane owner while another cohort would copy.
                code = unsafe { progress(&context, self, &mut pending) };
                self.state(|f| {
                    assert_eq!(f.requests, 1, "early progress never sends");
                    assert!(f.acks.is_empty(), "early progress must never ACK");
                    assert!(f.posted.len() <= 3);
                    assert_eq!(copied(f), 0, "early progress never touches payload");
                });
            }
            self.state(|f| f.early_refusal = pending.refusal);
            let code = if code == 0 {
                // SAFETY: fresh stack context, same retained lane/banks/control.
                unsafe {
                    finish(
                        &context,
                        self,
                        &mut pending,
                        &outputs,
                        successor,
                        &mut Deliveries(self),
                    )
                }
            } else {
                code
            };
            phases = pending.phases;
            code
        } else {
            // SAFETY: distinct banks/control stay live through the whole engine.
            unsafe {
                read(
                    &context,
                    self,
                    123,
                    &entries,
                    &ORDER[..entries.len()],
                    &outputs,
                    &mut phases,
                    successor,
                    &mut Deliveries(self),
                )
            }
        };
        self.state(|f| {
            // Engine phases are nested: initial post is already in control,
            // while all receive/verify/ACK work is disjoint from that setup.
            assert_eq!(phases.requests, 1);
            assert_eq!(phases.miss_entries, entries.len() as u64);
            assert!(
                phases.engine_ns
                    >= phases.control_ns
                        + phases.receive_ns
                        + phases.verify_ns
                        + phases.ack_ns
                        + phases.miss_copy_ns
            );
            assert!(phases.engine_ns >= phases.post_ns);
            f.phases = phases;
        });
        code
    }
    fn verify_output(&self) {
        self.state(|f| {
            for (entry, bank) in f.entries.iter().zip(ORDER) {
                let start = bank as usize * 3 * protocol::TLShareSlotBytes as usize;
                let slot = &f.slab[start + 64..start + protocol::TLShareSlotBytes as usize];
                let (bytes, rest) = slot.split_at(entry.length as usize);
                assert!(bytes == payload(entry)[0], "{entry:?}");
                assert!(untouched(rest), "{entry:?}");
            }
            let held = f.held.unwrap_or(f.entries.len());
            assert_eq!(copied(f), held);
            for (entry, output) in f.entries.iter().zip(&f.outputs).take(held) {
                assert!(*output == payload(entry)[0], "{entry:?}");
            }
        });
    }
}
/// Checks each delivery against the fixture: its outputs already hold their
/// payload.
struct Deliveries<'a>(&'a Harness);
impl Delivery for Deliveries<'_> {
    fn delivered(&mut self, first: usize, end: usize) {
        self.0.state(|f| {
            for (index, bank) in ORDER.iter().enumerate().take(end).skip(first) {
                let entry = &f.entries[index];
                assert!(f.outputs[index] == payload(entry)[0], "entry {index}");
                if f.scribble {
                    let start = *bank as usize * 3 * protocol::TLShareSlotBytes as usize + 64;
                    f.slab[start..start + entry.length as usize].fill(0x5a);
                }
            }
            f.delivered.push((first, end, f.acks.len()));
        });
    }
}
impl ReadState for Harness {
    fn ready(&self) -> c_int {
        panic!("a batch starts no stream")
    }
    fn post(&self, id: u64, sequence: u64, bank: u32, lengths: &[u32]) -> c_int {
        self.state(|f| {
            assert_eq!(id, f.id);
            assert_eq!(lengths, &[64 + f.entries[sequence as usize].length]);
            assert_eq!(bank, ORDER[sequence as usize]);
            assert!(f.posted.len() < 3);
            let fail = f.post_error == Some(f.posts);
            f.posts += 1;
            if fail {
                return libc::EIO;
            }
            f.posted.push((sequence as usize, bank));
            0
        })
    }
    fn poll(&self, _: u64, _: u64, _: &[u32]) -> c_int {
        panic!("batch engine uses retained group progress")
    }
    fn poll_progress(
        &self,
        id: u64,
        sequence: u64,
        lengths: &[u32],
        progress: &mut crate::verbs::ReceiveProgress,
        wait: bool,
        until: usize,
    ) -> c_int {
        self.state(|f| {
            assert_eq!(id, f.id);
            assert!((1..=lengths.len()).contains(&until));
            assert_eq!(f.posted.len(), lengths.len() - progress.completed);
            // As verbs does: a wait already satisfied makes no poll.
            if wait && progress.seen[..until].iter().all(|&seen| seen) {
                return 0;
            }
            if wait {
                let copied = copied(f);
                f.waits.push((sequence, copied));
            }
            let count = if wait {
                f.posted.len()
            } else {
                f.progress_returns
                    .pop_front()
                    .unwrap_or(0)
                    .min(f.posted.len())
            };
            f.polls += 1;
            if f.poll_error {
                return libc::EIO;
            }
            let trickle = wait && f.trickle;
            for delivered in 0..count {
                if trickle && delivered > 0 {
                    if progress.seen[..until].iter().all(|&seen| seen) {
                        break;
                    }
                    f.polls += 1;
                }
                // Retire later IDs first to exercise partial out-of-order
                // handoff; a trickle keeps the group's last for last.
                let at = if trickle {
                    f.posted.len().max(2) - 2
                } else {
                    f.posted.len() - 1
                };
                let (index, bank) = f.posted.remove(at);
                let relative = index - sequence as usize;
                assert!(!progress.seen[relative]);
                progress.seen[relative] = true;
                progress.completed += 1;
                let length = lengths[relative];
                let entry = &f.entries[index];
                assert_eq!(length, 64 + entry.length);
                let start = bank as usize * 3 * protocol::TLShareSlotBytes as usize;
                let bytes = &mut f.slab[start..start + length as usize];
                if f.refusal != 0 {
                    // The server fills exactly the first group, at its lengths.
                    assert!(index < 3);
                    bytes.fill(0);
                    let (mut id, mut offset, mut length) = (f.id, entry.offset, entry.length);
                    let mut sequence = index as u64;
                    match f.refusal_fault {
                        1 => id += 1,
                        2 => sequence += 1,
                        3 => offset += 1,
                        4 => length -= 1,
                        _ => (),
                    }
                    let status = if f.refusal_fault == 5 { 0 } else { f.refusal };
                    crate::protocol::encode_refusal(
                        bytes, id, sequence, offset, length, status, crc,
                    );
                    if f.refusal_fault == 6 {
                        bytes[60] ^= 1;
                    }
                    continue;
                }
                bytes[64..].copy_from_slice(&payload(entry)[0]);
                let mut header = DataHeader::new(
                    f.id,
                    index as u64,
                    entry.offset,
                    entry.length,
                    crc(&bytes[64..]),
                );
                if f.corrupt == Some(index) && f.corrupt_left != 0 {
                    f.corrupt_left -= 1;
                    match f.fault {
                        1 => header.magic ^= 1,
                        2 => header.version = 20,
                        3 => header.request_id += 1,
                        4 => header.sequence += 1,
                        5 => header.offset += 1,
                        6 => header.length = u32::MAX,
                        _ => header.checksum ^= 1,
                    }
                }
                header.encode(bytes);
            }
            0
        })
    }
    fn uplink(&self, frame: &mut Uplink, starts: bool) -> c_int {
        self.state(|f| {
            f.frames.push(*frame);
            let kind = frame.kind;
            if kind == TLShareUplinkBatch {
                // A standalone request follows its first group, which the
                // server fills, and may ring; a successor's names request 77
                // and never rings, its first group posted only once that
                // one's final group retired.
                assert!(f.acks.is_empty());
                assert_eq!((frame.request, frame.count), (f.id, f.entries.len()));
                assert_eq!(frame.entries(), &f.entries[..]);
                match f.follows {
                    None => {
                        assert!(starts && frame.ack_request == 0);
                        assert_eq!(f.posted.len(), f.entries.len().min(3));
                    }
                    Some(remaining) => {
                        assert!(!starts && frame.ack_request == 77);
                        let posted = if remaining == 0 {
                            f.entries.len().min(3)
                        } else {
                            0
                        };
                        assert_eq!(f.posted.len(), posted);
                    }
                }
                f.requests += 1;
                return if f.request_error { libc::EIO } else { 0 };
            }
            // An ACK never rings: the server is inside its transaction.
            assert!(!starts);
            assert_eq!(frame.ack_request, f.id);
            let next = frame.ack_next;
            let status = frame.ack_status;
            assert_eq!(kind, TLShareUplinkReadAck);
            assert_eq!((frame.request, frame.count), (0, 0));
            if status == 0 {
                assert_eq!(next as usize, f.entries.len());
                assert!(f.posted.is_empty());
            } else {
                assert_eq!(status, libc::EBADMSG as u32);
                assert_eq!(Some(next as usize), f.corrupt);
                assert_eq!(f.posted[0].0, next as usize);
            }
            f.acks.push((next, status));
            let copied = copied(f);
            f.acked.push(copied);
            if f.ack_error { libc::EIO } else { 0 }
        })
    }
    fn publish(&self, _: u32, _: u64, _: u32) -> bool {
        panic!("engine must not publish before final ACK")
    }
    fn discard(&self, _: u32) {
        panic!("failure cannot free DMA-owned banks")
    }
    fn rearm(&self, _: &[u32]) -> bool {
        panic!("unpublished batch reservations stay owned")
    }
}
fn transfer(_: *mut u8, _: usize, _: bool, _: bool) -> Result<usize, c_int> {
    panic!("a batch never uses the control channel")
}
fn poll(_: bool, _: c_int) -> Result<(c_int, c_int), c_int> {
    panic!("untimed")
}
fn duplicate() -> Result<c_int, c_int> {
    panic!("no duplicate")
}
const PEER: Peer = Peer {
    transfer,
    poll,
    duplicate,
};

#[test]
fn verified_groups_copy_while_later_groups_are_in_flight() {
    for count in [1, 2, 3, 4, 7, 11, 12] {
        for (split, follows) in [
            (false, None),
            (true, None),
            (true, Some(0)),
            (true, Some(2)),
        ] {
            let h = Harness::new(count);
            h.state(|f| f.follows = follows);
            assert_eq!(h.run_mode(split), 0);
            h.verify_output();
            h.state(|f| {
                // Each group waits with every earlier group copied and its
                // own untouched; every entry, the final group's included,
                // is copied before the ACK.
                let waits: Vec<_> = (0..count)
                    .step_by(3)
                    .map(|first| (first as u64, first))
                    .collect();
                assert_eq!(f.waits, waits);
                assert_eq!(f.acked, vec![count]);
                // Each group is delivered once it verified and copied, the
                // final one's before the ACK.
                let delivered: Vec<_> = (0..count)
                    .step_by(3)
                    .map(|first| (first, (first + 3).min(count), 0))
                    .collect();
                assert_eq!(f.delivered, delivered);
                // One BATCH and one ACK on the uplink; the control channel
                // is never used (its fake panics), and there is no
                // response or Ready.
                assert_eq!(
                    (f.posts, f.polls, f.requests, f.frames.len()),
                    (count, count.div_ceil(3), 1, 2)
                );
                assert_eq!(f.acks, vec![(count as u64, 0)]);
                assert_eq!(f.frames[1].kind as u64, TLShareUplinkReadAck as u64);
            });
        }
    }
}
#[test]
fn retried_suffix_copies_only_after_its_own_verification() {
    for fault in 0..=6 {
        let h = Harness::new(12);
        h.state(|f| {
            f.corrupt = Some(4);
            f.corrupt_left = 1;
            f.fault = fault;
        });
        assert_eq!(h.run(), 0);
        h.verify_output();
        h.state(|f| {
            assert_eq!(f.acks, vec![(4, libc::EBADMSG as u32), (12, 0)]);
            // Entry 3 verified before the failure and copies once. Entry 4
            // and the rest of its group were received but never verified.
            let first = [(0, 0), (3, 3), (6, 4), (9, 4)];
            let retry = [(4, 4), (7, 7), (10, 10)];
            assert_eq!(f.waits, [&first[..], &retry[..]].concat());
            assert_eq!(f.acked, vec![4, 12]);
            // Entry 3 is delivered with its group's verified prefix; the
            // rest only once the retry pass verified them.
            assert_eq!(
                f.delivered,
                [(0, 3, 0), (3, 4, 0), (4, 7, 1), (7, 10, 1), (10, 12, 1)]
            );
            // Entries 4 to 11 post again, and every poll is one of those
            // seven waits.
            assert_eq!((f.posts, f.polls), (20, 7));
        });
    }
    // A refused retry ACK fails the request after only verified copies.
    let h = Harness::new(12);
    h.state(|f| {
        f.corrupt = Some(4);
        f.corrupt_left = 1;
        f.ack_error = true;
    });
    assert_eq!(h.run(), libc::EIO);
    h.state(|f| {
        assert_eq!(f.acks, vec![(4, libc::EBADMSG as u32)]);
        assert_eq!(f.acked, vec![4]);
        assert_eq!(copied(f), 4);
    });
}
#[test]
fn a_delivered_entry_is_never_copied_again() {
    // Each delivery overwrites its entries' frames: any later copy of them,
    // by a retry or otherwise, would reach the outputs.
    for count in [1, 4, 12] {
        for corrupt in [None, Some(0), Some(count / 2), Some(count - 1)] {
            for early in [0, 2] {
                let h = Harness::new(count);
                h.state(|f| {
                    f.scribble = true;
                    f.corrupt = corrupt;
                    f.corrupt_left = 1;
                    f.progress_returns = vec![3; early].into();
                });
                assert_eq!(h.run_with_progress(early > 0, early), 0);
                h.state(|f| {
                    assert_eq!(copied(f), count);
                    for (entry, output) in f.entries.iter().zip(&f.outputs) {
                        assert!(*output == payload(entry)[0], "{entry:?}");
                    }
                    // Every entry once, in order: a gap-free cover.
                    let mut next = 0;
                    for &(first, end, _) in &f.delivered {
                        assert_eq!(first, next);
                        next = end;
                    }
                    assert_eq!(next, count);
                    // None after the success ACK.
                    assert!(f.delivered.iter().all(|&(_, _, acks)| acks < f.acks.len()));
                });
            }
        }
    }
    // A failed transaction delivered only what verified before it failed.
    for (corrupt_left, ack_error, delivered) in [(4, false, 4), (0, true, 12)] {
        let h = Harness::new(12);
        h.state(|f| {
            f.scribble = true;
            f.corrupt = Some(4);
            f.corrupt_left = corrupt_left;
            f.ack_error = ack_error;
        });
        assert_eq!(h.run(), libc::EIO);
        h.state(|f| {
            assert_eq!(f.delivered.last().map(|d| d.1), Some(delivered));
            assert_eq!(copied(f), delivered);
        });
    }
}
#[test]
fn partial_post_poll_ack_and_retry_failure_never_release_banks() {
    for fault in 0..5 {
        let h = Harness::new(5);
        h.state(|f| match fault {
            0 => f.post_error = Some(1),
            1 => f.poll_error = true,
            2 => f.ack_error = true,
            3 => {
                f.corrupt = Some(4);
                f.corrupt_left = 4;
            }
            _ => f.post_error = Some(4),
        });
        assert_ne!(h.run(), 0, "fault {fault}");
        h.state(|f| {
            if fault == 0 {
                assert_eq!(f.posted.len(), 1);
                assert_eq!(f.requests, 0);
                assert!(f.phases.control_ns >= f.phases.post_ns);
                assert_eq!(
                    (f.phases.receive_ns, f.phases.verify_ns, f.phases.ack_ns),
                    (0, 0, 0)
                );
            }
            if fault == 1 {
                assert!(untouched(&f.slab));
                assert_eq!((f.phases.verify_ns, f.phases.ack_ns), (0, 0));
            }
            if fault == 2 {
                // Every output copied before the refused ACK; still a failure.
                assert_eq!(f.acked, vec![5]);
            }
            if fault == 3 {
                assert_eq!(f.acks.len(), 3);
                // The failing frame is never verified, so it is never copied.
                assert_eq!(f.acked, vec![4; 3]);
                assert_eq!(copied(f), 4);
            }
            if fault != 2 && fault != 3 {
                // Includes a failed repost: the next group posts before a copy.
                assert_eq!(copied(f), 0);
            }
        });
    }
}
#[test]
fn uplink_send_failure_keeps_banks_owned() {
    for count in [1, 3, 4, 12] {
        for split in [false, true] {
            let h = Harness::new(count);
            h.state(|f| f.request_error = true);
            // Publication, discard and rearm panic in this fixture: a failed
            // request frees no bank and leaves its receives to QP retirement.
            assert_eq!(h.run_mode(split), libc::EIO);
            h.state(|f| {
                assert_eq!((f.requests, f.polls), (1, 0));
                assert_eq!(f.posted.len(), count.min(3));
                assert!(f.acks.is_empty());
                assert_eq!(
                    (f.phases.receive_ns, f.phases.verify_ns, f.phases.ack_ns),
                    (0, 0, 0)
                );
            });
        }
    }
}
#[test]
fn refusal_returns_the_status_without_posting_the_next_group() {
    for count in [1, 2, 3, 4, 12] {
        for (split, trickle) in [(false, false), (true, false), (false, true), (true, true)] {
            let h = Harness::new(count);
            h.state(|f| {
                f.refusal = libc::EBADF as u32;
                f.trickle = trickle;
            });
            assert_eq!(h.run_mode(split), libc::EBADF);
            h.state(|f| {
                // Exactly the first group was posted and retired, its frames
                // landing one per poll in a trickle: no receive is left
                // behind, no ACK is sent and no byte is copied.
                let polls = if trickle { count.min(3) } else { 1 };
                assert_eq!((f.posts, f.polls, f.requests), (count.min(3), polls, 1));
                assert!(f.posted.is_empty() && f.acks.is_empty());
                assert_eq!(copied(f), 0);
            });
        }
    }
}
#[test]
fn malformed_refusal_is_a_protocol_error() {
    for fault in 1..=6 {
        let h = Harness::new(4);
        h.state(|f| {
            f.refusal = libc::EBADF as u32;
            f.refusal_fault = fault;
        });
        assert_eq!(h.run(), libc::EPROTO, "fault {fault}");
        h.state(|f| {
            assert_eq!((f.posts, f.polls), (3, 1));
            assert!(f.acks.is_empty());
        });
    }
}
#[test]
fn early_progress_records_a_successor_refusal_for_its_owner() {
    for count in [1, 3, 4, 12] {
        let h = Harness::new(count);
        h.state(|f| {
            f.refusal = libc::EACCES as u32;
            f.follows = Some(2);
            f.progress_returns = vec![3, 3].into();
        });
        // Early progress retires the refused first group and reports success
        // to the transaction it runs on; the successor's owner gets the errno.
        assert_eq!(h.run_with_progress(true, 2), libc::EACCES);
        h.state(|f| {
            assert_eq!(f.early_refusal, libc::EACCES);
            assert_eq!((f.posts, f.polls), (count.min(3), 1));
            assert!(f.posted.is_empty() && f.frames.len() == 1);
            assert_eq!(f.phases.early_retired_groups, 1);
        });
    }
}
#[test]
fn invalid_entries_rejected_before_first_post() {
    for fault in 0..8 {
        let h = Harness::new(2);
        h.state(|f| match fault {
            0 => f.entries.clear(),
            1 => f.entries[0].handle = 0,
            2 => f.entries[0].length = 0,
            3 => f.entries[0].length = 1048577,
            4 => f.entries[0].offset = i64::MAX as u64,
            // Every entry has an output, or none does (a successor's start).
            5 => f.held = Some(3),
            6 => f.held = Some(1),
            _ => f.null_output = true,
        });
        assert_eq!(h.run(), libc::EINVAL);
        h.state(|f| {
            assert_eq!((f.posts, f.polls, f.frames.len()), (0, 0, 0));
            assert_eq!(
                (
                    f.phases.control_ns,
                    f.phases.post_ns,
                    f.phases.receive_ns,
                    f.phases.verify_ns,
                    f.phases.ack_ns
                ),
                (0, 0, 0, 0, 0)
            );
        });
    }
}

#[test]
fn submitted_successor_waits_for_independent_owner_and_preserves_retry_errors() {
    for count in [2, 3, 4, 12] {
        let h = Harness::new(count);
        h.state(|f| {
            f.corrupt = Some(count - 1);
            f.corrupt_left = 1;
        });
        assert_eq!(h.run_mode(true), 0);
        h.verify_output();
        h.state(|f| {
            assert_eq!(f.requests, 1);
            assert_eq!(
                f.acks,
                vec![
                    ((count - 1) as u64, libc::EBADMSG as u32),
                    (count as u64, 0)
                ]
            );
        });
    }
    for fault in 0..3 {
        let h = Harness::new(12);
        h.state(|f| match fault {
            0 | 1 => f.post_error = Some(fault + 1),
            _ => f.poll_error = true,
        });
        assert_ne!(h.run_mode(true), 0);
        h.state(|f| {
            if fault < 2 {
                assert_eq!(f.posts, fault + 2);
                assert_eq!(f.posted.len(), fault + 1);
                assert_eq!((f.requests, f.polls), (0, 0));
            }
            assert!(f.acks.is_empty());
        });
    }
}

#[test]
fn early_retired_prefix_and_partial_group_resume_before_crc_suffix_retry() {
    for returns in [vec![1], vec![3, 1], vec![0, 1, 2, 2, 1, 3, 1, 2]] {
        for corrupt in [None, Some(1), Some(4)] {
            let h = Harness::new(12);
            h.state(|f| {
                f.progress_returns = returns.clone().into();
                f.corrupt = corrupt;
                f.corrupt_left = u32::from(corrupt.is_some());
            });
            assert_eq!(h.run_with_progress(true, returns.len()), 0);
            h.verify_output();
            h.state(|f| {
                assert_eq!(f.requests, 1);
                assert_eq!(f.phases.early_polls, returns.len() as u64);
                assert_eq!(
                    f.phases.early_retired_groups,
                    match returns.len() {
                        1 => 0,
                        2 => 1,
                        _ => 4,
                    }
                );
                assert!(f.phases.engine_ns >= f.phases.early_ns);
                if let Some(index) = corrupt {
                    assert_eq!(f.acks, vec![(index as u64, libc::EBADMSG as u32), (12, 0)]);
                    // Every original receive was retired before the retry ACK;
                    // the oracle rejects re-posting if three are still live.
                    assert_eq!(f.posts, 12 + 12 - index);
                } else {
                    assert_eq!(f.acks, vec![(12, 0)]);
                }
            });
        }
    }
}

#[test]
fn early_progress_errors_keep_posted_suffix_owned() {
    for fault in 0..2 {
        let h = Harness::new(12);
        h.state(|f| {
            f.progress_returns = vec![1, 2].into();
            match fault {
                0 => f.post_error = Some(4), // second post of next group
                _ => f.poll_error = true,
            }
        });
        assert_ne!(h.run_with_progress(true, 2), 0);
        h.state(|f| {
            assert!(f.acks.is_empty());
            if fault == 0 {
                assert_eq!(f.posted.len(), 1);
                assert_eq!(f.posts, 5);
                assert_eq!(f.phases.early_retired_groups, 1);
            } else {
                assert_eq!(f.posted.len(), 3);
            }
        });
    }
}

/// Observes the successor hooks against the fixture's uplink and RQ state.
struct Recorder<'a> {
    harness: &'a Harness,
    // Each call in order: ('r', remaining) for request, ('p', 0) for
    // post_first, ('a', 0) for absorb.
    calls: Vec<(char, usize)>,
    // Outputs copied and ACKs sent at each post_first.
    posts: Vec<(usize, usize)>,
    follows: Vec<u64>,
    fail_request: bool,
    fail_post: bool,
    // What absorb returns: 0, or what it found in the successor's frames.
    absorbed: c_int,
}
impl<'a> Recorder<'a> {
    fn new(harness: &'a Harness) -> Self {
        Self {
            harness,
            calls: Vec::new(),
            posts: Vec::new(),
            follows: Vec::new(),
            fail_request: false,
            fail_post: false,
            absorbed: 0,
        }
    }
}
impl Successor for Recorder<'_> {
    fn request(&mut self, follows: u64, remaining: usize) -> Result<(), c_int> {
        // The frames still to land are within the lead.
        self.harness.state(|f| {
            let left = &f.entries[f.entries.len() - remaining..];
            let bytes: usize = left.iter().map(|entry| entry.length as usize).sum();
            assert!(bytes <= SUCCESSOR_LEAD_BYTES, "{remaining} frames");
        });
        // Never once this transaction's success ACK was sent.
        self.harness
            .state(|f| assert!(f.acks.iter().all(|&(_, status)| status != 0)));
        self.calls.push(('r', remaining));
        self.follows.push(follows);
        if self.fail_request {
            Err(libc::EIO)
        } else {
            Ok(())
        }
    }
    fn post_first(&mut self) -> Result<(), c_int> {
        let seen = self.harness.state(|f| (copied(f), f.acks.len()));
        self.calls.push(('p', 0));
        self.posts.push(seen);
        if self.fail_post {
            Err(libc::EIO)
        } else {
            Ok(())
        }
    }
    fn absorb(&mut self) -> Result<(), c_int> {
        self.calls.push(('a', 0));
        match self.absorbed {
            0 => Ok(()),
            error => Err(error),
        }
    }
}

fn requests(remaining: &[usize]) -> Vec<(char, usize)> {
    remaining.iter().map(|&r| ('r', r)).collect()
}

#[test]
fn successor_requests_come_at_the_last_frames_of_an_accepted_pass() {
    // (entries, remaining at each frame landing that leaves at most 3 MiB of
    // payload). The fixture's entries cycle through 1 B, 4 KiB, 16 KiB and
    // 1 MiB: only twelve of them hold more than 3 MiB, until their fourth
    // frame landed.
    for (count, landing) in [
        (1, &[][..]),
        (2, &[1][..]),
        (3, &[2, 1][..]),
        (4, &[3, 2, 1][..]),
        (5, &[4, 3, 2, 1][..]),
        (12, &[8, 7, 6, 5, 4, 3, 2, 1][..]),
    ] {
        for split in [false, true] {
            let h = Harness::new(count);
            let mut recorder = Recorder::new(&h);
            assert_eq!(h.run_with_successor(split, 0, &mut recorder), 0);
            h.verify_output();
            // Then the final retire posts a successor's first group before
            // that group is verified, the late offer follows, and one more
            // precedes the success ACK.
            let mut expected = requests(landing);
            expected.extend([('p', 0), ('r', 0), ('r', 0)]);
            assert_eq!(recorder.calls, expected, "{count}");
            assert!(recorder.follows.iter().all(|&id| id == 123));
            let unverified = (count - 1) / 3 * 3;
            assert_eq!(recorder.posts, [(unverified, 0)]);
            h.state(|f| assert_eq!(f.acks, vec![(count as u64, 0)]));
        }
    }
    // A promoted successor whose early progress retired a prefix offers at
    // once when what is left is within the lead: no frame, for one whose
    // groups all retired.
    for (count, returns, first) in [(4, vec![3], 1), (3, vec![3], 0), (1, vec![1], 0)] {
        let h = Harness::new(count);
        h.state(|f| f.progress_returns = returns.clone().into());
        let mut recorder = Recorder::new(&h);
        assert_eq!(h.run_with_successor(true, returns.len(), &mut recorder), 0);
        h.verify_output();
        assert_eq!(recorder.calls[0], ('r', first), "{count}");
        assert_eq!(recorder.calls.last(), Some(&('r', 0)));
    }
    // A refused batch was never accepted: nothing goes behind it.
    for count in [1, 4] {
        let h = Harness::new(count);
        h.state(|f| f.refusal = libc::EBADF as u32);
        let mut recorder = Recorder::new(&h);
        assert_eq!(h.run_with_successor(false, 0, &mut recorder), libc::EBADF);
        assert!(recorder.calls.is_empty());
    }
}

#[test]
fn small_entries_offer_from_the_first_landing_and_whole_payloads_at_the_last_three() {
    // A batch of 16 KiB pages is within the lead once the server accepted
    // it; one of whole 1 MiB payloads offers at its last three frames.
    for (length, landing) in [
        (16384, &[11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1][..]),
        (1048576, &[3, 2, 1][..]),
    ] {
        let h = Harness::new(12);
        h.state(|f| f.entries.iter_mut().for_each(|entry| entry.length = length));
        let mut recorder = Recorder::new(&h);
        assert_eq!(h.run_with_successor(false, 0, &mut recorder), 0);
        h.verify_output();
        let mut expected = requests(landing);
        expected.extend([('p', 0), ('r', 0), ('r', 0)]);
        assert_eq!(recorder.calls, expected, "{length}");
    }
    // A promoted successor of pages whose early progress retired its first
    // group offers at once, with nine of its frames still to land.
    let h = Harness::new(12);
    h.state(|f| {
        f.entries.iter_mut().for_each(|entry| entry.length = 16384);
        f.progress_returns = vec![3].into();
    });
    let mut recorder = Recorder::new(&h);
    assert_eq!(h.run_with_successor(true, 1, &mut recorder), 0);
    h.verify_output();
    assert_eq!(recorder.calls[0], ('r', 9));
}

#[test]
fn a_failed_pass_absorbs_and_requests_only_in_the_retry() {
    // A failure found before the pass's lead: no request in that pass; its
    // final retire still posts, and the absorb precedes the retry ACK. The
    // retry pass, from the failed entry, offers once within its own lead.
    let h = Harness::new(12);
    h.state(|f| {
        f.corrupt = Some(1);
        f.corrupt_left = 1;
    });
    let mut recorder = Recorder::new(&h);
    assert_eq!(h.run_with_successor(false, 0, &mut recorder), 0);
    h.verify_output();
    let mut expected = vec![('p', 0), ('a', 0)];
    expected.extend(requests(&[8, 7, 6, 5, 4, 3, 2, 1]));
    expected.extend([('p', 0), ('r', 0), ('r', 0)]);
    assert_eq!(recorder.calls, expected);
    // A failure in the final group: the successor went first.
    let h = Harness::new(12);
    h.state(|f| {
        f.corrupt = Some(11);
        f.corrupt_left = 1;
    });
    let mut recorder = Recorder::new(&h);
    assert_eq!(h.run_with_successor(false, 0, &mut recorder), 0);
    h.verify_output();
    let mut expected = requests(&[8, 7, 6, 5, 4, 3, 2, 1]);
    expected.extend([('p', 0), ('r', 0), ('a', 0), ('p', 0), ('r', 0), ('r', 0)]);
    assert_eq!(recorder.calls, expected);
}

#[test]
fn successor_failures_never_send_the_success_ack() {
    for (fail_request, fail_post) in [(true, false), (false, true)] {
        for count in [2, 12] {
            let h = Harness::new(count);
            let mut recorder = Recorder::new(&h);
            recorder.fail_request = fail_request;
            recorder.fail_post = fail_post;
            assert_eq!(h.run_with_successor(false, 0, &mut recorder), libc::EIO);
            // The failing call is the last.
            let last = if fail_request { 'r' } else { 'p' };
            assert_eq!(recorder.calls.last().unwrap().0, last, "{count}");
            assert_eq!(recorder.calls.iter().filter(|c| c.0 == last).count(), 1);
            h.state(|f| assert!(f.acks.is_empty()));
        }
    }
}

#[test]
fn an_absorb_failure_fails_the_pass_without_its_retry() {
    // Revoked admission (EACCES) or a malformed refusal (EPROTO) in the
    // successor's absorbed group, or a lost lane (EIO): the transaction
    // fails with it, after a failure early in the pass or in its final
    // group. Nothing is posted again and no retry ACK goes to a lane that
    // is ending.
    for (corrupt, before) in [(1, &[][..]), (11, &[8, 7, 6, 5, 4, 3, 2, 1][..])] {
        for absorbed in [libc::EACCES, libc::EPROTO, libc::EIO] {
            let h = Harness::new(12);
            h.state(|f| {
                f.corrupt = Some(corrupt);
                f.corrupt_left = 1;
            });
            let mut recorder = Recorder::new(&h);
            recorder.absorbed = absorbed as c_int;
            assert_eq!(
                h.run_with_successor(false, 0, &mut recorder),
                absorbed as c_int
            );
            let mut expected = requests(before);
            expected.push(('p', 0));
            if corrupt == 11 {
                expected.push(('r', 0));
            }
            expected.push(('a', 0));
            assert_eq!(recorder.calls, expected, "{corrupt} {absorbed}");
            h.state(|f| {
                assert_eq!(f.posts, 12);
                assert!(f.posted.is_empty() && f.acks.is_empty());
            });
        }
    }
}

#[test]
fn a_successor_sent_at_its_predecessor_final_retire_posts_first() {
    for count in [1, 3, 4, 12] {
        for returns in [vec![], vec![3]] {
            let h = Harness::new(count);
            h.state(|f| {
                f.follows = Some(0);
                f.progress_returns = returns.clone().into();
            });
            assert_eq!(h.run_with_progress(true, returns.len()), 0);
            h.verify_output();
            h.state(|f| {
                // Its BATCH went behind request 77; this engine sends only
                // its own ACK.
                assert_eq!((f.requests, f.frames.len()), (1, 2));
                assert_eq!(f.acks, vec![(count as u64, 0)]);
            });
        }
    }
}

#[test]
fn an_absorbed_successor_is_resent_under_a_new_id() {
    for (count, trickle) in [
        (1, false),
        (3, false),
        (12, false),
        (2, true),
        (3, true),
        (12, true),
    ] {
        let h = Harness::new(count);
        h.state(|f| {
            f.follows = Some(2);
            f.trickle = trickle;
        });
        let (context, _, outputs) = h.lend();
        let mut pending = Pending {
            id: 123,
            entries: h.state(|f| f.entries.clone()),
            banks: ORDER,
            phases: BatchPhases::default(),
            received: 0,
            receive: crate::verbs::ReceiveProgress::default(),
            sent: false,
            posted: false,
            refusal: 0,
        };
        // SAFETY: the fixture owns the lane, banks and outputs throughout.
        unsafe {
            assert_eq!(request(&context, &h, &mut pending, 77, 2), 0);
            assert_eq!(post_first(&context, &h, &mut pending), 0);
            // Request 77's pass failed: its first group lands and is
            // discarded, frame 0 checked for a refusal. Every receive of
            // that group retires before absorb returns, however its frames
            // arrive, and nothing is posted meanwhile.
            let fresh = || {
                h.state(|f| f.id = 124);
                124
            };
            assert_eq!(absorb(&context, &h, &mut pending, fresh), 0);
            assert_eq!(
                (pending.id, pending.sent, pending.posted, pending.received),
                (124, false, false, 0)
            );
            h.state(|f| {
                assert!(f.posted.is_empty());
                let polls = if trickle { count.min(3) } else { 1 };
                assert_eq!((f.posts, f.polls, copied(f)), (count.min(3), polls, 0));
            });
            // Resent in the retry pass, send-only, its first group posted at
            // that pass's final retire.
            assert_eq!(request(&context, &h, &mut pending, 77, 1), 0);
            h.state(|f| assert!(f.posted.is_empty()));
            assert_eq!(post_first(&context, &h, &mut pending), 0);
            assert_eq!(
                finish(
                    &context,
                    &h,
                    &mut pending,
                    &outputs,
                    &mut (),
                    &mut Deliveries(&h)
                ),
                0
            );
        }
        h.verify_output();
        h.state(|f| {
            let batches: Vec<_> = f
                .frames
                .iter()
                .filter(|u| u.kind as u64 == TLShareUplinkBatch as u64)
                .map(|u| (u.request, u.ack_request))
                .collect();
            assert_eq!(batches, [(123, 77), (124, 77)]);
            assert_eq!(f.acks, vec![(count as u64, 0)]);
        });
    }
    // A refusal in the absorbed group is recorded for the successor's owner
    // and not resent; revoked admission (EACCES) and a malformed refusal
    // (EPROTO) also fail the transaction ahead.
    for (status, fault, returned) in [
        (libc::EBADF, 0, 0),
        (libc::EACCES, 0, libc::EACCES),
        (libc::EBADF, 6, libc::EPROTO),
    ] {
        let h = Harness::new(4);
        h.state(|f| {
            f.follows = Some(0);
            f.refusal = status as u32;
            f.refusal_fault = fault;
        });
        let (context, _, outputs) = h.lend();
        let mut pending = Pending {
            id: 123,
            entries: h.state(|f| f.entries.clone()),
            banks: ORDER,
            phases: BatchPhases::default(),
            received: 0,
            receive: crate::verbs::ReceiveProgress::default(),
            sent: false,
            posted: false,
            refusal: 0,
        };
        // SAFETY: as above.
        unsafe {
            assert_eq!(request(&context, &h, &mut pending, 77, 0), 0);
            assert_eq!(absorb(&context, &h, &mut pending, || 124), returned);
            let recorded = if fault == 0 { status } else { libc::EPROTO };
            assert_eq!(pending.refusal, recorded as c_int);
            assert!(pending.sent && pending.id == 123);
            assert_eq!(
                finish(
                    &context,
                    &h,
                    &mut pending,
                    &outputs,
                    &mut (),
                    &mut Deliveries(&h)
                ),
                recorded as c_int
            );
        }
        h.state(|f| assert!(f.acks.is_empty() && f.posted.is_empty()));
    }
}
