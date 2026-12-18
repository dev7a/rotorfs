//! The shared region (region.rs) over real shared memory objects, each
//! mapped twice in this process as the Agent and the extension map one in
//! theirs: the layout against literals, creation and the checks of `open`,
//! the ring, a seat's request from its beginning to its end, the waits, and
//! the Agent's checks under an extension that writes anything, anywhere, at
//! any time. Every object's name is unlinked
//! when its test lets it go, however the test ends, so no test leaves one.
//! The wake across two processes is CoreRust/tests/region_processes.rs.
use crate::{
    cell, protocol,
    region::{
        self, Descriptor, REQUEST, RESPONSE, Region, SEAT_FEED, SEAT_SLOTS, TLRegionDescriptor,
        TLRegionHead, TLRegionSeat, Word,
    },
};
use errno::{Errno, set_errno};
use proptest::{prelude::*, sample::Index};
use std::{
    cell::Cell,
    collections::HashSet,
    ffi::{CString, c_int, c_void},
    mem::{self, offset_of},
    ptr,
    sync::atomic::{AtomicBool, AtomicPtr, AtomicU32, Ordering},
    thread,
    time::{Duration, Instant},
};

const HEAD: usize = region::TLRegionHeadBytes as usize;
const RING: usize = region::TLRegionRingDescriptors as usize;
const SEATS: usize = region::TLRegionSeats as usize;
const RING_AT: usize = offset_of!(TLRegionHead, ring);
const SEATS_AT: usize = offset_of!(TLRegionHead, seats);
const SEAT: usize = size_of::<TLRegionSeat>();
const DESCRIPTOR: usize = size_of::<TLRegionDescriptor>();
const TAIL: usize = offset_of!(TLRegionHead, tail);
const HEAD_WORD: usize = offset_of!(TLRegionHead, head);
const OPEN: u32 = region::TLRegionOperationOpen;
const FEED: u32 = region::TLRegionOperationFeed;
const CANCEL: u32 = region::TLRegionOperationCancel;
const DONE: u32 = region::TLRegionSeatDone as u32;
const RESPONDED: u32 = region::TLRegionSeatResponse as u32;
const REFUSED: u32 = region::TLRegionSeatRefused as u32;
/// The counts the Agent stores while it serves a request.
const COUNTS: [Word; 5] = [
    Word::Ready,
    Word::Taken,
    Word::Rewind,
    Word::Pass,
    Word::Retries,
];
const READ: u32 = protocol::TLShareCellOperationRead;
const WRITE: u32 = protocol::TLShareCellOperationWrite;
const BATCH: u32 = protocol::TLShareCellOperationBatch;
/// A full cell's payload.
const CELL: u64 = protocol::TLShareCellPayloadBytes as u64;
/// A small slab: 8 slots of 256 bytes, so the region is not whole pages.
const SLOTS: u16 = 8;
const SLOT: usize = 256;
/// A slab with a slot for every cell of the longest read, and more.
const MANY: u16 = 512;
/// Longer than any test waits for what must happen at once: a wait that
/// lasts this long failed. A wait on a seat with this slice that lasts half
/// of it lost its wake, as region::wait sleeps for 60 s at most.
const LONG: Duration = Duration::from_secs(60);

// The region's slab is the client's, and a seat lists a read's whole table.
const _: () = assert!(crate::cache::SLOTS == region::TLRegionSlots as usize);
const _: () = assert!(crate::cells::port_read::CELLS == SEAT_SLOTS);

/// A name no other test of this process and no other process uses, with no
/// object under it. A run that was killed leaves its names, and a later
/// process may have its ID: such a name goes before a test uses it.
fn name() -> CString {
    static NEXT: AtomicU32 = AtomicU32::new(0);
    let next = NEXT.fetch_add(1, Ordering::Relaxed);
    let name = CString::new(format!("/rfs-t{}-{next}", std::process::id())).unwrap();
    let _ = region::unlink(&name);
    name
}

/// A name that is unlinked when its test lets it go, however the test ends.
struct Name(CString);
impl Name {
    fn new() -> Self {
        Self(name())
    }
}
impl Drop for Name {
    fn drop(&mut self) {
        let _ = region::unlink(&self.0);
    }
}

/// Sets a flag when it drops, so that a thread that runs until the flag
/// stops however its test ends.
struct Stop<'a>(&'a AtomicBool);
impl Drop for Stop<'_> {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Relaxed);
    }
}

/// One region as its two processes hold it: the Agent's mapping, which
/// created it, and the extension's. Its name is unlinked already.
struct Pair {
    agent: Region,
    extension: Region,
}
fn pair_of(slots: u16, slot_bytes: usize) -> Pair {
    let name = Name::new();
    let agent = Region::create(&name.0, slots, slot_bytes).unwrap();
    let extension = Region::open(&name.0, agent.bytes()).unwrap();
    Pair { agent, extension }
}
fn pair() -> Pair {
    pair_of(SLOTS, SLOT)
}

/// The 32-bit word `at` bytes into the head of the mapping, as a process
/// that follows no rule reaches it.
fn word(region: &Region, at: usize) -> &AtomicU32 {
    assert!(at.is_multiple_of(4) && at + 4 <= HEAD);
    // SAFETY: an aligned word of the head, which starts HEAD before the
    // slab, in a mapping that lives as long as the region.
    unsafe { &*region.slab().sub(HEAD).add(at).cast::<AtomicU32>() }
}
fn peek(region: &Region, at: usize) -> u32 {
    word(region, at).load(Ordering::SeqCst)
}
fn poke(region: &Region, at: usize, value: u32) {
    word(region, at).store(value, Ordering::SeqCst);
}
/// Writes `bytes` over the head from `at`.
fn scribble(region: &Region, at: usize, bytes: &[u8]) {
    assert!(at + bytes.len() <= HEAD);
    // SAFETY: within the head of a live mapping; a raw copy, as the other
    // process writes.
    unsafe {
        ptr::copy_nonoverlapping(bytes.as_ptr(), region.slab().sub(HEAD).add(at), bytes.len())
    };
}
fn seat_at(seat: usize, member: usize) -> usize {
    SEATS_AT + seat * SEAT + member
}

fn read(length: u64) -> cell::Request {
    cell::Request {
        operation: READ,
        handle: 7,
        offset: 4096,
        length,
        ..Default::default()
    }
}
fn write(length: u64) -> cell::Request {
    cell::Request {
        operation: WRITE,
        count: 1,
        handle: 7,
        length,
        ..Default::default()
    }
}
fn batch(lengths: &[u32]) -> cell::Request {
    let mut request = cell::Request {
        operation: BATCH,
        count: lengths.len() as u32,
        ..Default::default()
    };
    for (index, length) in lengths.iter().enumerate() {
        request.entries[index] = protocol::ReadBatchEntry {
            handle: 7,
            offset: (index as u64) << 24,
            length: *length,
        };
    }
    request
}
fn record(request: &cell::Request) -> [u8; REQUEST] {
    let mut out = [0; REQUEST];
    cell::encode_request(request, &mut out);
    out
}
/// The cells of a request's data that a seat lists slots for.
fn needed(request: &cell::Request) -> u64 {
    match request.operation {
        READ => request.length.div_ceil(CELL),
        BATCH => request
            .entries()
            .iter()
            .map(|entry| u64::from(entry.length).div_ceil(CELL))
            .sum(),
        _ => 0,
    }
}
fn indexes(slots: &[region::Slot]) -> Vec<u16> {
    slots.iter().map(|slot| slot.index()).collect()
}

#[test]
fn the_layout_and_the_values_are_the_literals() {
    assert_eq!(region::TLRegionMagic, 0x544c5247);
    assert_eq!(region::TLRegionMagic.to_be_bytes(), *b"TLRG");
    assert_eq!(region::TLRegionVersion, 3);
    assert_eq!(region::TLRegionHeadBytes, 16384);
    assert_eq!(region::TLRegionRingDescriptors, 32);
    assert_eq!(region::TLRegionSeats, 3);
    assert_eq!(
        (region::TLRegionSeatSlots, region::TLRegionSeatFeed),
        (384, 128)
    );
    assert_eq!(region::TLRegionSlots, 2468);
    assert_eq!(protocol::TLShareCellSlotBytes, 69_632);
    assert_eq!(region::TLRegionBytes, 16_384 + 171_851_776);
    assert_eq!(region::TLRegionNameBytes, 31);
    assert_eq!(
        [
            region::TLRegionStatePending,
            region::TLRegionStateAttached,
            region::TLRegionStateLost,
            region::TLRegionStateFailed,
            region::TLRegionStateDetached,
            region::TLRegionStateFaulted
        ],
        [0, 1, 2, 3, 4, 5]
    );
    assert_eq!([OPEN, FEED, CANCEL], [1, 2, 3]);
    assert_eq!([DONE, RESPONDED, REFUSED], [1, 2, 4]);

    assert_eq!(size_of::<TLRegionDescriptor>(), 32);
    assert_eq!(offset_of!(TLRegionDescriptor, operation), 0);
    assert_eq!(offset_of!(TLRegionDescriptor, seat), 4);
    assert_eq!(offset_of!(TLRegionDescriptor, id), 8);
    assert_eq!(offset_of!(TLRegionDescriptor, a), 16);
    assert_eq!(offset_of!(TLRegionDescriptor, b), 24);

    assert_eq!(size_of::<TLRegionSeat>(), 2048);
    assert_eq!(offset_of!(TLRegionSeat, request), 0);
    assert_eq!(offset_of!(TLRegionSeat, slots), 320);
    assert_eq!(offset_of!(TLRegionSeat, feed), 1088);
    assert_eq!(offset_of!(TLRegionSeat, sleeping), 1344);
    assert_eq!(offset_of!(TLRegionSeat, reservedExtension), 1348);
    assert_eq!(offset_of!(TLRegionSeat, event), 1408);
    assert_eq!(offset_of!(TLRegionSeat, ready), 1412);
    assert_eq!(offset_of!(TLRegionSeat, status), 1416);
    assert_eq!(offset_of!(TLRegionSeat, taken), 1420);
    assert_eq!(offset_of!(TLRegionSeat, rewind), 1424);
    assert_eq!(offset_of!(TLRegionSeat, pass), 1428);
    assert_eq!(offset_of!(TLRegionSeat, retries), 1432);
    assert_eq!(offset_of!(TLRegionSeat, flags), 1436);
    assert_eq!(offset_of!(TLRegionSeat, serving), 1440);
    assert_eq!(offset_of!(TLRegionSeat, reservedWords), 1448);
    assert_eq!(offset_of!(TLRegionSeat, response), 1472);
    assert_eq!(offset_of!(TLRegionSeat, reserved), 1600);
    assert_eq!((REQUEST, RESPONSE), (320, 128));

    assert_eq!(size_of::<TLRegionHead>(), 16384);
    assert_eq!(offset_of!(TLRegionHead, magic), 0);
    assert_eq!(offset_of!(TLRegionHead, version), 4);
    assert_eq!(offset_of!(TLRegionHead, regionBytes), 8);
    assert_eq!(offset_of!(TLRegionHead, slotBytes), 16);
    assert_eq!(offset_of!(TLRegionHead, slots), 20);
    assert_eq!(offset_of!(TLRegionHead, channel), 24);
    assert_eq!(offset_of!(TLRegionHead, state), 28);
    assert_eq!(offset_of!(TLRegionHead, error), 32);
    assert_eq!(offset_of!(TLRegionHead, waiting), 36);
    assert_eq!(offset_of!(TLRegionHead, reservedAgent), 40);
    assert_eq!(offset_of!(TLRegionHead, tail), 64);
    assert_eq!(offset_of!(TLRegionHead, head), 68);
    assert_eq!(offset_of!(TLRegionHead, rung), 72);
    assert_eq!(offset_of!(TLRegionHead, reservedRing), 76);
    assert_eq!(offset_of!(TLRegionHead, ring), 128);
    assert_eq!(offset_of!(TLRegionHead, seats), 1152);
    assert_eq!(offset_of!(TLRegionHead, cells), 7296);
    assert_eq!(offset_of!(TLRegionHead, reservedCells), 12232);
    assert_eq!(offset_of!(TLRegionHead, adviceEnable), 12288);
    assert_eq!(offset_of!(TLRegionHead, reservedAdviceEnable), 12292);
    assert_eq!(offset_of!(TLRegionHead, adviceSequence), 12416);
    assert_eq!(offset_of!(TLRegionHead, reservedAdviceSequence), 12420);
    assert_eq!(offset_of!(TLRegionHead, adviceFile), 12424);
    assert_eq!(offset_of!(TLRegionHead, adviceSize), 12432);
    assert_eq!(offset_of!(TLRegionHead, adviceOffset), 12440);
    assert_eq!(offset_of!(TLRegionHead, adviceIssuedNS), 12448);
    assert_eq!(offset_of!(TLRegionHead, advicePathLength), 12456);
    assert_eq!(offset_of!(TLRegionHead, advicePath), 12464);
    assert_eq!(offset_of!(TLRegionHead, reserved), 13488);
    // The seats end where the table of cells starts, and the table, an
    // entry for each slot, ends where the padding ahead of adviceEnable starts.
    assert_eq!(SEATS_AT + SEATS * SEAT, 7296);
    assert_eq!(7296 + 2 * region::TLRegionSlots as usize, 12232);
}

/// The Agent creates a region and the extension opens it by its name and
/// length, with the geometry the Agent gave it. The name names one object,
/// and unlinking it leaves both mappings.
#[test]
fn a_created_region_opens_until_its_name_is_unlinked() {
    let name = Name::new();
    let agent = Region::create(&name.0, SLOTS, SLOT).unwrap();
    assert_eq!(agent.bytes(), HEAD + SLOTS as usize * SLOT);
    assert_eq!((agent.slots(), agent.slot_bytes()), (SLOTS, SLOT));
    // The head the Agent wrote, and nothing else: state pending, an empty
    // ring.
    assert_eq!(peek(&agent, 0), region::TLRegionMagic as u32);
    assert_eq!(peek(&agent, 4), region::TLRegionVersion as u32);
    assert_eq!(
        (peek(&agent, 8), peek(&agent, 12)),
        (agent.bytes() as u32, 0)
    );
    assert_eq!(
        (peek(&agent, 16), peek(&agent, 20)),
        (SLOT as u32, SLOTS.into())
    );
    assert!((24..HEAD).step_by(4).all(|at| peek(&agent, at) == 0));
    assert_eq!(agent.pop(), Ok(None));

    assert_eq!(
        Region::create(&name.0, SLOTS, SLOT).unwrap_err(),
        libc::EEXIST
    );
    let extension = Region::open(&name.0, agent.bytes()).unwrap();
    assert_eq!(extension.bytes(), agent.bytes());
    assert_eq!((extension.slots(), extension.slot_bytes()), (SLOTS, SLOT));
    assert_eq!(extension.state(), region::TLRegionStatePending);
    assert_ne!(extension.slab(), agent.slab());

    assert_eq!(region::unlink(&name.0), Ok(()));
    assert_eq!(region::unlink(&name.0), Err(libc::ENOENT));
    assert_eq!(
        Region::open(&name.0, agent.bytes()).unwrap_err(),
        libc::ENOENT
    );
    agent.set_channel(9);
    assert_eq!(extension.channel(), 9);
}

thread_local! {
    /// The errno this thread's next ftruncate fails with, in place of the
    /// call.
    static UNSIZED: Cell<Option<c_int>> = const { Cell::new(None) };
}
/// libSystem's ftruncate, or the failure the calling thread's test asked
/// for. This test binary defines ftruncate, so the static linker binds
/// every call in it here, as it does for the clock (clock_hooks.rs); every
/// other thread's calls go to libSystem's.
///
/// # Safety
/// ftruncate's contract.
#[unsafe(no_mangle)]
unsafe extern "C" fn ftruncate(descriptor: c_int, length: libc::off_t) -> c_int {
    if let Some(error) = UNSIZED.take() {
        set_errno(Errno(error));
        return -1;
    }
    static REAL: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
    let mut function = REAL.load(Ordering::Relaxed);
    if function.is_null() {
        // SAFETY: a terminated symbol name; RTLD_NEXT searches the images
        // loaded after this one, where libSystem defines it.
        function = unsafe { libc::dlsym(libc::RTLD_NEXT, c"ftruncate".as_ptr()) };
        assert!(!function.is_null(), "ftruncate is not in libSystem");
        REAL.store(function, Ordering::Relaxed);
    }
    // SAFETY: libSystem's ftruncate has this signature.
    let real: unsafe extern "C" fn(c_int, libc::off_t) -> c_int =
        unsafe { mem::transmute(function) };
    // SAFETY: the caller's arguments, passed on.
    unsafe { real(descriptor, length) }
}

/// A region the kernel has no memory for fails with ENOBUFS, never with
/// ENOMEM: the host of an attach takes ENOMEM for a port with no queue pair
/// to give, and connects the folder over a slower route for it. Any other
/// errno is the step's own. Nothing is left under the name either way.
#[test]
fn a_region_with_no_memory_is_enobufs() {
    let name = Name::new();
    for (error, expected) in [(libc::ENOMEM, libc::ENOBUFS), (libc::ENOSPC, libc::ENOSPC)] {
        UNSIZED.set(Some(error));
        assert_eq!(Region::create(&name.0, SLOTS, SLOT).unwrap_err(), expected);
        assert_eq!(UNSIZED.get(), None);
        assert_eq!(region::unlink(&name.0), Err(libc::ENOENT));
    }
    assert!(Region::create(&name.0, SLOTS, SLOT).is_ok());
}

/// A name is 1 to 31 bytes: a longer one is refused before the kernel sees
/// it, and one of 31 bytes names an object.
#[test]
fn a_name_is_one_to_31_bytes() {
    let long = CString::new(format!("/{}", "n".repeat(31))).unwrap();
    assert_eq!(long.to_bytes().len(), 32);
    assert_eq!(
        Region::create(&long, SLOTS, SLOT).unwrap_err(),
        libc::ENAMETOOLONG
    );
    assert_eq!(
        Region::open(&long, HEAD + 1).unwrap_err(),
        libc::ENAMETOOLONG
    );
    assert_eq!(region::unlink(&long), Err(libc::ENAMETOOLONG));
    for call in [
        Region::create(c"", SLOTS, SLOT),
        Region::open(c"", HEAD + 1),
    ] {
        assert_eq!(call.unwrap_err(), libc::EINVAL);
    }
    assert_eq!(region::unlink(c""), Err(libc::EINVAL));

    let unique = name();
    let unique = unique.to_str().unwrap();
    let longest = Name(CString::new(format!("{unique}{}", "n".repeat(31 - unique.len()))).unwrap());
    assert_eq!(longest.0.to_bytes().len(), 31);
    // The lengthened name is this test's alone as well, and a killed run's
    // object of it goes first, as `name` does for its own names.
    let _ = region::unlink(&longest.0);
    let agent = Region::create(&longest.0, SLOTS, SLOT).unwrap();
    assert!(Region::open(&longest.0, agent.bytes()).is_ok());
}

/// A region has at least one slot of at least one byte, and no more of
/// either than its head's words hold. A refused geometry creates nothing.
#[test]
fn a_geometry_no_region_has_creates_nothing() {
    let name = Name::new();
    for (slots, slot_bytes) in [(0, SLOT), (SLOTS, 0), (SLOTS, u32::MAX as usize + 1)] {
        assert_eq!(
            Region::create(&name.0, slots, slot_bytes).unwrap_err(),
            libc::EINVAL
        );
        assert_eq!(region::unlink(&name.0), Err(libc::ENOENT));
    }
}

/// The extension is told the region's length, and takes only an object of
/// that length whose head says the same: the magic, the version, the length
/// and slots that make it.
#[test]
fn open_checks_the_object_before_it_uses_it() {
    let name = Name::new();
    let agent = Region::create(&name.0, SLOTS, SLOT).unwrap();
    let bytes = agent.bytes();
    let open = |bytes| Region::open(&name.0, bytes).map(|_| ()).unwrap_err();
    // No region is a head alone.
    assert_eq!(open(HEAD), libc::EINVAL);
    assert_eq!(open(0), libc::EINVAL);
    // Another count of pages; the same pages and another length.
    assert_eq!(open(bytes + 16 * 1024), libc::EPROTO);
    assert_eq!(open(bytes - 1), libc::EPROTO);
    assert_eq!(open(bytes + 1), libc::EPROTO);
    for (at, value) in [
        (offset_of!(TLRegionHead, magic), 0),
        (
            offset_of!(TLRegionHead, magic),
            region::TLRegionMagic as u32 + 1,
        ),
        (offset_of!(TLRegionHead, version), 0),
        (
            offset_of!(TLRegionHead, version),
            region::TLRegionVersion as u32 + 1,
        ),
        (offset_of!(TLRegionHead, regionBytes), bytes as u32 - 1),
        (offset_of!(TLRegionHead, regionBytes) + 4, 1),
        (offset_of!(TLRegionHead, slots), 0),
        (offset_of!(TLRegionHead, slots), u32::from(SLOTS) - 1),
        (offset_of!(TLRegionHead, slots), u32::from(u16::MAX) + 1),
        (offset_of!(TLRegionHead, slotBytes), 0),
        (offset_of!(TLRegionHead, slotBytes), SLOT as u32 + 1),
    ] {
        let written = peek(&agent, at);
        poke(&agent, at, value);
        assert_eq!(open(bytes), libc::EPROTO, "{value} at {at}");
        poke(&agent, at, written);
    }
    // The same slab cut another way is a geometry that makes the length.
    poke(
        &agent,
        offset_of!(TLRegionHead, slots),
        u32::from(SLOTS) * 2,
    );
    poke(&agent, offset_of!(TLRegionHead, slotBytes), SLOT as u32 / 2);
    let halves = Region::open(&name.0, bytes).unwrap();
    assert_eq!((halves.slots(), halves.slot_bytes()), (SLOTS * 2, SLOT / 2));
    // The Agent keeps the geometry it created.
    assert_eq!((agent.slots(), agent.slot_bytes()), (SLOTS, SLOT));
}

/// What one mapping stores the other loads: the Agent's words in the head
/// and in each seat, the extension's request and lists, and the slab.
#[test]
fn two_mappings_share_the_region() {
    let Pair { agent, extension } = pair();
    agent.set_channel(0x1234);
    agent.set_state(region::TLRegionStateFailed, libc::EIO as u32);
    assert_eq!(extension.channel(), 0x1234);
    assert_eq!(extension.state(), region::TLRegionStateFailed);
    assert_eq!(extension.error(), libc::EIO as u32);
    // A new state counts as a change of every seat.
    assert_eq!([0, 1, 2].map(|seat| extension.event(seat)), [1; 3]);

    let words = [
        (Word::Ready, offset_of!(TLRegionSeat, ready)),
        (Word::Taken, offset_of!(TLRegionSeat, taken)),
        (Word::Rewind, offset_of!(TLRegionSeat, rewind)),
        (Word::Pass, offset_of!(TLRegionSeat, pass)),
        (Word::Retries, offset_of!(TLRegionSeat, retries)),
    ];
    for seat in 0..SEATS {
        for (index, (word, member)) in words.into_iter().enumerate() {
            let value = 0x0101_0101 * (1 + seat as u32) + index as u32;
            agent.set(seat, word, value);
            assert_eq!(extension.get(seat, word), value);
            assert_eq!(peek(&extension, seat_at(seat, member)), value);
        }
        let response: [u8; RESPONSE] = std::array::from_fn(|index| (seat * 100 + index) as u8);
        agent.finish(seat, 5 + seat as u32, false, Some(&response));
        assert_eq!(extension.response(seat), response);
        assert_eq!(extension.status(seat), 5 + seat as u32);
        assert_eq!(extension.flags(seat), DONE | RESPONDED);
        for (member, value) in [
            (offset_of!(TLRegionSeat, status), 5 + seat as u32),
            (offset_of!(TLRegionSeat, flags), DONE | RESPONDED),
        ] {
            assert_eq!(peek(&extension, seat_at(seat, member)), value);
        }
        assert_eq!(extension.event(seat), 2);
        assert_eq!(
            peek(&agent, seat_at(seat, offset_of!(TLRegionSeat, event))),
            2
        );

        let request = read(3 * CELL - seat as u64);
        extension.put_request(seat, &record(&request));
        assert_eq!(agent.request(seat), Ok(request));
        let listed = [5 - seat as u16, 0, 7];
        extension.put_slots(seat, &listed);
        assert_eq!(indexes(&agent.landing(seat, &request, 3).unwrap()), listed);
    }

    // Each slot is where its index says, in both mappings, and the last
    // slot's last byte is the region's.
    let slots = agent.landing(0, &read(3 * CELL), 3).unwrap();
    for slot in slots.iter() {
        let at = slot.index() as usize * SLOT;
        assert_eq!(agent.slot(*slot), agent.slab().wrapping_add(at));
        // SAFETY: both ends of one slot of live mappings, written and read
        // with raw copies by this one thread.
        unsafe {
            agent.slot(*slot).write(slot.index() as u8 + 1);
            agent.slot(*slot).add(SLOT - 1).write(0xa5);
            assert_eq!(extension.slab().add(at).read(), slot.index() as u8 + 1);
            assert_eq!(extension.slab().add(at + SLOT - 1).read(), 0xa5);
        }
    }
    assert_eq!(
        agent.slot(slots[2]).wrapping_add(SLOT),
        agent.slab().wrapping_sub(HEAD).wrapping_add(agent.bytes())
    );
}

/// A folder lane's region: 2,468 slots of 69,632 bytes behind the head,
/// whole pages, whose last byte both mappings reach.
#[test]
fn a_lanes_region_is_its_whole_slab() {
    let Pair { agent, extension } = pair_of(
        region::TLRegionSlots as u16,
        protocol::TLShareCellSlotBytes as usize,
    );
    assert_eq!(agent.bytes(), region::TLRegionBytes as usize);
    assert_eq!(extension.bytes(), 171_868_160);
    let last = agent.bytes() - HEAD - 1;
    // SAFETY: the last byte of both live mappings, written and read with
    // raw copies by this one thread.
    unsafe {
        extension.slab().add(last).write(0x5a);
        assert_eq!(agent.slab().add(last).read(), 0x5a);
    }
}

/// Everything the Agent says of one seat, as the extension loads it:
/// `serving` first, then the flags, the status, the counts and the response.
fn said(extension: &Region, seat: usize) -> (u64, u32, u32, [u32; 5], [u8; RESPONSE]) {
    (
        extension.serving(seat),
        extension.flags(seat),
        extension.status(seat),
        COUNTS.map(|word| extension.get(seat, word)),
        extension.response(seat),
    )
}

/// A seat serves nothing until the Agent begins a request on it. Beginning
/// the next zeroes all the request before left, its flags, status, counts
/// and response, and publishes the new ID without signaling `event`. No
/// request has the ID 0, and the others' seats are not touched.
#[test]
fn begin_zeroes_the_request_before_and_publishes_the_next() {
    let Pair { agent, extension } = pair();
    let nothing = (0, 0, 0, [0; 5], [0; RESPONSE]);
    for seat in 0..SEATS {
        assert_eq!(said(&extension, seat), nothing);
    }
    assert_eq!(agent.begin(1, 7), Ok(()));
    assert_eq!(said(&extension, 1), (7, 0, 0, [0; 5], [0; RESPONSE]));
    assert_eq!(extension.event(1), 0);
    for (index, word) in COUNTS.into_iter().enumerate() {
        agent.set(1, word, 10 + index as u32);
    }
    let response = [0xee; RESPONSE];
    agent.finish(1, libc::EIO as u32, true, Some(&response));
    let ended = (
        7,
        DONE | RESPONDED | REFUSED,
        libc::EIO as u32,
        [10, 11, 12, 13, 14],
        response,
    );
    assert_eq!(said(&extension, 1), ended);
    assert_eq!(extension.event(1), 1);

    // No request is 0: the seat keeps what it says.
    assert_eq!(agent.begin(1, 0), Err(libc::EPROTO));
    assert_eq!(said(&extension, 1), ended);
    assert_eq!(extension.event(1), 1);

    // The ID is the seat's 64-bit word.
    let id = 0x0102_0304_0506_0708;
    assert_eq!(agent.begin(1, id), Ok(()));
    assert_eq!(said(&extension, 1), (id, 0, 0, [0; 5], [0; RESPONSE]));
    assert_eq!(extension.event(1), 1);
    let at = seat_at(1, offset_of!(TLRegionSeat, serving));
    assert_eq!(
        (peek(&agent, at), peek(&agent, at + 4)),
        (0x0506_0708, 0x0102_0304)
    );
    for seat in [0, 2] {
        assert_eq!(said(&extension, seat), nothing);
        assert_eq!(extension.event(seat), 0);
    }
}

/// The end of a request is its status and flags that say Done, with the
/// response record and its flag when the request has one, and the Refused
/// flag when the server refused it. The counts stay as the request left
/// them, and the end counts one change.
#[test]
fn finish_publishes_the_result_with_and_without_a_response() {
    let Pair { agent, extension } = pair();
    let response: [u8; RESPONSE] = std::array::from_fn(|index| index as u8 + 1);
    let none = [0; RESPONSE];
    for (round, (seat, status, refused, record)) in [
        (0, 0, false, None),
        (2, 0, false, Some(&response)),
        (0, libc::EACCES as u32, true, None),
        // After a request that left a response, one that has none.
        (2, libc::EBADMSG as u32, false, None),
        (2, libc::EIO as u32, true, Some(&response)),
    ]
    .into_iter()
    .enumerate()
    {
        let id = round as u64 + 1;
        let before = extension.event(seat);
        agent.begin(seat, id).unwrap();
        agent.set(seat, Word::Ready, 3 * id as u32);
        // Not done: no flag, no status, no response yet.
        assert_eq!(
            said(&extension, seat),
            (id, 0, 0, [3 * id as u32, 0, 0, 0, 0], none)
        );
        agent.finish(seat, status, refused, record);
        let flags =
            DONE | if record.is_some() { RESPONDED } else { 0 } | if refused { REFUSED } else { 0 };
        assert_eq!(
            said(&extension, seat),
            (
                id,
                flags,
                status,
                [3 * id as u32, 0, 0, 0, 0],
                record.copied().unwrap_or(none)
            )
        );
        assert_eq!(extension.event(seat), before + 1);
    }
}

/// A slot's address comes only from an index the region itself checked.
#[test]
#[should_panic]
fn a_slot_another_region_checked_is_refused() {
    let large = pair();
    let small = pair_of(SLOTS / 2, SLOT);
    large.extension.put_slots(0, &[SLOTS - 1]);
    let slots = large.agent.landing(0, &read(1), 1).unwrap();
    small.agent.slot(slots[0]);
}

fn descriptor(index: u64) -> Descriptor {
    Descriptor {
        operation: [OPEN, FEED, CANCEL][index as usize % 3],
        seat: (index % SEATS as u64) as u32,
        id: 0x1111_1111_0000_0000 + index,
        a: !index,
        b: index << 40,
    }
}

/// A push that spares places of the ring leaves them to the pushes that
/// spare fewer, and takes them into account again once the Agent took a
/// descriptor.
#[test]
fn a_sparing_push_leaves_places_of_the_ring_free() {
    let Pair { agent, extension } = pair();
    let ring = RING as u64;
    for index in 0..ring - 2 {
        assert_eq!(extension.push_sparing(descriptor(index), 2), Ok(()));
    }
    let refused = Err(libc::EAGAIN);
    assert_eq!(extension.push_sparing(descriptor(ring - 2), 2), refused);
    assert_eq!(extension.push_sparing(descriptor(ring - 2), 1), Ok(()));
    assert_eq!(extension.push_sparing(descriptor(ring - 1), 1), refused);
    assert_eq!(extension.push(descriptor(ring - 1)), Ok(()));
    assert_eq!(extension.push(descriptor(ring)), refused);
    assert_eq!(agent.pop(), Ok(Some(descriptor(0))));
    assert_eq!(extension.push_sparing(descriptor(ring), 1), refused);
    assert_eq!(extension.push(descriptor(ring)), Ok(()));
    for index in 1..=ring {
        assert_eq!(agent.pop(), Ok(Some(descriptor(index))));
    }
    assert_eq!(agent.pop(), Ok(None));
    // No ring has more places to spare than it has.
    assert_eq!(
        extension.push_sparing(descriptor(0), RING as u32 + 1),
        refused
    );
    assert_eq!(extension.push_sparing(descriptor(0), RING as u32), refused);
    assert_eq!(
        extension.push_sparing(descriptor(0), RING as u32 - 1),
        Ok(())
    );
}

/// The ring hands descriptors over in the order they were pushed, holds 32,
/// refuses the next with EAGAIN until one is taken, and goes round.
#[test]
fn the_ring_keeps_order_fills_and_goes_round() {
    let Pair { agent, extension } = pair();
    assert_eq!(agent.pop(), Ok(None));
    let mut pushed = 0;
    let mut popped = 0;
    // Uneven runs, so every fill from empty to full starts at each place.
    for run in (1..=RING as u64).chain([RING as u64; 4]).chain(1..=7) {
        for _ in 0..run {
            assert_eq!(extension.push(descriptor(pushed)), Ok(()));
            pushed += 1;
        }
        assert_eq!(peek(&agent, TAIL), pushed as u32);
        if run == RING as u64 {
            assert_eq!(extension.push(descriptor(pushed)), Err(libc::EAGAIN));
            assert_eq!(agent.pop(), Ok(Some(descriptor(popped))));
            popped += 1;
            assert_eq!(extension.push(descriptor(pushed)), Ok(()));
            pushed += 1;
            assert_eq!(extension.push(descriptor(pushed)), Err(libc::EAGAIN));
        }
        while popped < pushed {
            assert_eq!(agent.pop(), Ok(Some(descriptor(popped))));
            popped += 1;
            assert_eq!(peek(&extension, HEAD_WORD), popped as u32);
        }
        assert_eq!(agent.pop(), Ok(None));
    }
    assert!(pushed > 20 * RING as u64);
    // A descriptor lies in the ring as the record says.
    let at = RING_AT + (pushed as usize % RING) * DESCRIPTOR;
    let sent = Descriptor {
        operation: FEED,
        seat: 2,
        id: 0x0102_0304_0506_0708,
        a: 0x1112_1314_1516_1718,
        b: 0x2122_2324_2526_2728,
    };
    extension.push(sent).unwrap();
    assert_eq!((peek(&agent, at), peek(&agent, at + 4)), (FEED, 2));
    let long = |at| u64::from(peek(&agent, at)) | u64::from(peek(&agent, at + 4)) << 32;
    assert_eq!(
        [long(at + 8), long(at + 16), long(at + 24)],
        [sent.id, sent.a, sent.b]
    );
    assert_eq!(agent.pop(), Ok(Some(sent)));
}

/// The Agent takes nothing from a ring whose tail is not 0 to 32 past its
/// own head, and no descriptor with an operation that is none or a seat the
/// head has not. Its head stays, and what the extension writes over the
/// published head changes nothing.
#[test]
fn pop_refuses_a_ring_the_extension_broke() {
    let Pair { agent, extension } = pair();
    for index in 0..3 {
        extension.push(descriptor(index)).unwrap();
    }
    assert_eq!(agent.pop(), Ok(Some(descriptor(0))));
    // The Agent's head is 1.
    for tail in [0, 1 + RING as u32 + 1, u32::MAX, 0x8000_0000] {
        poke(&extension, TAIL, tail);
        assert_eq!(agent.pop(), Err(libc::EPROTO), "tail {tail}");
        assert_eq!(peek(&agent, HEAD_WORD), 1);
    }
    poke(&extension, TAIL, 1);
    assert_eq!(agent.pop(), Ok(None));
    poke(&extension, TAIL, 3);
    let at = RING_AT + DESCRIPTOR;
    for (member, value) in [(0, 0), (0, 4), (0, u32::MAX), (4, 3), (4, u32::MAX)] {
        let written = peek(&agent, at + member);
        poke(&extension, at + member, value);
        assert_eq!(agent.pop(), Err(libc::EPROTO), "{value} at {member}");
        assert_eq!(peek(&agent, HEAD_WORD), 1);
        poke(&extension, at + member, written);
    }
    // The published head is the extension's to read, not the Agent's.
    poke(&extension, HEAD_WORD, 0);
    assert_eq!(agent.pop(), Ok(Some(descriptor(1))));
    assert_eq!(peek(&agent, HEAD_WORD), 2);
    // A full ring past the Agent's head is the most it takes.
    poke(&extension, TAIL, 2 + RING as u32);
    for _ in 0..RING {
        assert!(matches!(agent.pop(), Ok(Some(_)) | Err(libc::EPROTO)));
    }
}

/// An Agent that arms for a wait finds a descriptor pushed before it, which
/// it has not taken, and does not wait; with none left it finds nothing.
/// Its wait's number is in the head while it waits, and 0 once it disarms.
#[test]
fn arming_finds_a_descriptor_pushed_before_it() {
    const WAITING: usize = offset_of!(TLRegionHead, waiting);
    let Pair { agent, extension } = pair();
    assert!(!agent.arm(1));
    assert_eq!(peek(&extension, WAITING), 1);
    agent.disarm();
    assert_eq!(peek(&extension, WAITING), 0);
    extension.push(descriptor(0)).unwrap();
    extension.push(descriptor(1)).unwrap();
    assert!(agent.arm(2));
    assert_eq!(agent.pop(), Ok(Some(descriptor(0))));
    assert!(agent.arm(3));
    assert_eq!(agent.pop(), Ok(Some(descriptor(1))));
    assert!(!agent.arm(4));
    assert_eq!(peek(&extension, WAITING), 4);
    // The tail is the extension's to write: one past the Agent's head is
    // a descriptor to take, as far as arming goes.
    poke(&extension, TAIL, 7);
    assert!(agent.arm(5));
    agent.disarm();
    assert_eq!(peek(&extension, WAITING), 0);
}

/// A push rings only while the Agent waits, and once for each wait, however
/// many pushes come during it, from one thread or from several: the wait's
/// number is then noted as rung. A wait under a new number is rung again.
#[test]
fn a_push_rings_once_per_wait() {
    const RUNG: usize = offset_of!(TLRegionHead, rung);
    let Pair { agent, extension } = pair();
    // The Agent polls.
    extension.push(descriptor(0)).unwrap();
    assert!(!extension.rings());
    assert_eq!(agent.pop(), Ok(Some(descriptor(0))));
    // A wait.
    assert!(!agent.arm(7));
    extension.push(descriptor(1)).unwrap();
    assert!(extension.rings());
    assert_eq!(peek(&agent, RUNG), 7);
    extension.push(descriptor(2)).unwrap();
    assert!(!extension.rings());
    agent.disarm();
    assert_eq!(agent.pop(), Ok(Some(descriptor(1))));
    assert_eq!(agent.pop(), Ok(Some(descriptor(2))));
    extension.push(descriptor(3)).unwrap();
    assert!(!extension.rings());
    assert_eq!(agent.pop(), Ok(Some(descriptor(3))));
    // The next wait, rung by one of eight threads that push at once.
    assert!(!agent.arm(8));
    let rang = AtomicU32::new(0);
    thread::scope(|scope| {
        for index in 0..8 {
            let (extension, rang) = (&extension, &rang);
            scope.spawn(move || {
                extension.push(descriptor(4 + index)).unwrap();
                if extension.rings() {
                    rang.fetch_add(1, Ordering::Relaxed);
                }
            });
        }
    });
    assert_eq!(rang.load(Ordering::Relaxed), 1);
    assert_eq!(peek(&agent, RUNG), 8);
    agent.disarm();
}

/// The request record is copied out and decoded by the cell's rules.
#[test]
fn a_request_is_what_the_cells_rules_take() {
    let Pair { agent, extension } = pair();
    // A new region's seats hold no request.
    assert_eq!(agent.request(0), Err(libc::EPROTO));
    for (seat, request) in [read(1), batch(&[1, 4096, 1 << 20]), write(1 << 30)]
        .into_iter()
        .enumerate()
    {
        extension.put_request(seat, &record(&request));
        assert_eq!(agent.request(seat), Ok(request));
    }
    let mut bytes = record(&read(1));
    bytes[REQUEST - 1] = 1;
    extension.put_request(1, &bytes);
    assert_eq!(agent.request(1), Err(libc::EPROTO));
    assert_eq!(agent.request(0), Ok(read(1)));
}

/// A read's slots are as many as its cells, each one of the slab's, none
/// twice; a write lists none.
#[test]
fn a_read_lands_only_in_slots_of_the_slab_listed_once() {
    let Pair { agent, extension } = pair_of(MANY, 64);
    let all: Vec<u16> = (0..SEAT_SLOTS as u16).rev().collect();
    extension.put_slots(1, &all);
    let landing =
        |request: &cell::Request, count| agent.landing(1, request, count).map(|s| indexes(&s));
    // One slot for each cell, a short last cell among them.
    assert_eq!(landing(&read(1), 1), Ok(all[..1].to_vec()));
    assert_eq!(landing(&read(CELL), 1), Ok(all[..1].to_vec()));
    assert_eq!(landing(&read(CELL + 1), 2), Ok(all[..2].to_vec()));
    assert_eq!(landing(&read(384 * CELL), 384), Ok(all.clone()));
    // Each entry of a batch starts a cell.
    let entries = batch(&[1, CELL as u32 + 1, 1 << 20]);
    assert_eq!(landing(&entries, 1 + 2 + 16), Ok(all[..19].to_vec()));
    assert_eq!(
        landing(&batch(&[1 << 20; 12]), 192),
        Ok(all[..192].to_vec())
    );
    // The OPEN says how many it lists.
    for count in [0, 1, 3, 384, u64::MAX] {
        assert_eq!(landing(&read(CELL + 1), count), Err(libc::EPROTO));
    }
    assert_eq!(landing(&entries, 3), Err(libc::EPROTO));
    // A seat lists no more than a read's whole table.
    assert_eq!(landing(&read(384 * CELL + 1), 385), Err(libc::EPROTO));
    assert_eq!(landing(&read(1 << 30), 16384), Err(libc::EPROTO));
    // A write lists none.
    assert_eq!(landing(&write(1 << 20), 0), Ok(vec![]));
    assert_eq!(landing(&write(1 << 20), 1), Err(libc::EPROTO));
    assert_eq!(landing(&write(1 << 20), 17), Err(libc::EPROTO));
    // A slot past the slab, and the last one of it.
    extension.put_slots(1, &[3, MANY, 4]);
    assert_eq!(landing(&read(CELL), 1), Ok(vec![3]));
    assert_eq!(landing(&read(2 * CELL), 2), Err(libc::EPROTO));
    extension.put_slots(1, &[3, u16::MAX, 4]);
    assert_eq!(landing(&read(3 * CELL), 3), Err(libc::EPROTO));
    extension.put_slots(1, &[3, MANY - 1, 4]);
    assert_eq!(landing(&read(3 * CELL), 3), Ok(vec![3, MANY - 1, 4]));
    // A slot listed twice, among the cells and past them.
    extension.put_slots(1, &[3, 9, 3, 9]);
    assert_eq!(landing(&read(2 * CELL), 2), Ok(vec![3, 9]));
    assert_eq!(landing(&read(3 * CELL), 3), Err(libc::EPROTO));
    extension.put_slots(1, &[0, 0]);
    assert_eq!(landing(&read(2 * CELL), 2), Err(libc::EPROTO));
}

/// A FEED covers 1 to 128 cells of its write, the table among them, and
/// each lies where its sequence says in the feed, which goes round.
#[test]
fn a_feed_is_cells_of_its_write_in_slots_of_the_slab() {
    let Pair { agent, extension } = pair();
    // A table and 299 cells of data, the last one short.
    let request = write(298 * CELL + 1);
    let cells = 300;
    let fed = |request: &cell::Request, first, count| {
        agent.fed(2, request, first, count).map(|s| indexes(&s))
    };
    let slot = |sequence: u64| (sequence % u64::from(SLOTS)) as u16;
    for sequence in 0..SEAT_FEED as u64 {
        extension.put_feed(2, sequence, slot(sequence));
    }
    assert_eq!(fed(&request, 0, 1), Ok(vec![0]));
    assert_eq!(fed(&request, 0, 128), Ok((0..128).map(slot).collect()));
    assert_eq!(fed(&request, 5, 3), Ok(vec![5, 6, 7]));
    // The feed goes round: cell 250 lies where cell 122 did.
    for sequence in 250..260 {
        extension.put_feed(2, sequence, slot(sequence + 1));
    }
    assert_eq!(fed(&request, 250, 10), Ok((251..261).map(slot).collect()));
    assert_eq!(
        peek(&agent, seat_at(2, offset_of!(TLRegionSeat, feed)) + 2 * 122) & 0xffff,
        u32::from(slot(251))
    );
    for sequence in 0..SEAT_FEED as u64 {
        extension.put_feed(2, sequence, slot(sequence));
    }
    // Up to the write's last cell, and not past it.
    assert_eq!(fed(&request, cells - 1, 1).map(|s| s.len()), Ok(1));
    assert_eq!(fed(&request, cells - 128, 128).map(|s| s.len()), Ok(128));
    for (first, count) in [
        (0, 0),
        (0, 129),
        (cells, 1),
        (cells - 1, 2),
        (cells - 127, 128),
        (u64::MAX, 1),
        (u64::MAX - 127, 128),
        (1, u64::MAX),
    ] {
        assert_eq!(
            fed(&request, first, count),
            Err(libc::EPROTO),
            "{first} {count}"
        );
    }
    // Only a write is fed.
    assert_eq!(fed(&read(CELL), 0, 1), Err(libc::EPROTO));
    assert_eq!(fed(&batch(&[1]), 0, 1), Err(libc::EPROTO));
    // A slot past the slab refuses the run that covers it, and no other.
    extension.put_feed(2, 7, SLOTS);
    assert_eq!(fed(&request, 0, 7), Ok((0..7).map(slot).collect()));
    assert_eq!(fed(&request, 0, 8), Err(libc::EPROTO));
    assert_eq!(fed(&request, 7, 1), Err(libc::EPROTO));
    assert_eq!(fed(&request, 8, 4), Ok((8..12).map(slot).collect()));
    // A fed slot is only read, so one may be listed twice.
    extension.put_feed(2, 7, 6);
    assert_eq!(fed(&request, 6, 2), Ok(vec![6, 6]));
}

/// A wait that nothing ends returns on its time with the count it saw, and
/// leaves the seat not sleeping. A count that already moved returns at once.
/// A wait may also end early with the count unchanged, so the caller waits
/// again for the rest of its time.
#[test]
fn a_wait_ends_on_its_time_or_on_a_count_that_moved() {
    let Pair { agent, extension } = pair();
    let sleeping = seat_at(0, offset_of!(TLRegionSeat, sleeping));
    let slice = Duration::from_millis(5);
    let start = Instant::now();
    while start.elapsed() < slice {
        let rest = slice.saturating_sub(start.elapsed());
        assert_eq!(extension.await_event(0, 0, rest), Ok(0));
    }
    assert_eq!(peek(&agent, sleeping), 0);
    assert_eq!(extension.await_event(0, 0, Duration::ZERO), Ok(0));

    agent.signal(0);
    let start = Instant::now();
    assert_eq!(extension.await_event(0, 0, LONG), Ok(1));
    assert_eq!(extension.await_event(0, 7, LONG), Ok(1));
    assert!(start.elapsed() < LONG);
    assert_eq!(peek(&agent, sleeping), 0);

    // The same over a word no region holds.
    let alone = AtomicU32::new(3);
    assert_eq!(region::wait(&alone, 2, LONG), Ok(3));
    assert_eq!(region::wait(&alone, 3, slice), Ok(3));
    assert_eq!(region::wait(&alone, 3, Duration::ZERO), Ok(3));
    region::wake(&alone);
    assert!(start.elapsed() < LONG);
    // A seat that says it sleeps with no sleeper costs the Agent a call.
    poke(&extension, sleeping, u32::MAX);
    agent.signal(0);
    assert_eq!(extension.event(0), 2);
}

/// A wait that finds the count changed at once is no wait, one that ends
/// on its time spins and then sleeps, and the read profile counts the wait,
/// the sleep and its time. Other tests' waits add to the same counts, so
/// the profile is held to what this one adds at least.
#[test]
fn an_event_wait_counts_its_sleep() {
    use crate::read_profile::RotorFSReadProfileReadSnapshot;
    use region::EventWait;
    let Pair { agent, extension } = pair();
    agent.signal(2);
    assert_eq!(
        extension.watch_event(2, 0, LONG),
        (Ok(1), EventWait::AtOnce)
    );
    let slice = Duration::from_millis(2);
    let (event, waited) = extension.watch_event(2, 1, slice);
    assert_eq!(event, Ok(1));
    assert!(
        matches!(waited, EventWait::Slept(slept) if slept > Duration::ZERO),
        "{waited:?}"
    );
    let before = RotorFSReadProfileReadSnapshot();
    assert_eq!(extension.await_event(2, 1, slice), Ok(1));
    let after = RotorFSReadProfileReadSnapshot();
    assert!(after.event_waits > before.event_waits);
    assert!(after.event_sleeps > before.event_sleeps);
    assert!(after.event_sleep_ns > before.event_sleep_ns);
}

/// The extension's wait on `seat` until its count differs from `seen`,
/// waiting again after a wait that ended early with the count unchanged. A
/// wait whose wake was lost sleeps its whole slice of LONG, so one that
/// lasted half of it fails the test, and so do waits that keep ending early
/// for LONG in all.
fn awoken(extension: &Region, seat: usize, seen: u32) -> Result<u32, c_int> {
    let start = Instant::now();
    loop {
        let began = Instant::now();
        let event = extension.await_event(seat, seen, LONG);
        let waited = began.elapsed();
        assert!(
            waited < LONG / 2,
            "seat {seat}, count {seen}: the wake was lost: {waited:?}"
        );
        if event != Ok(seen) {
            return event;
        }
        assert!(
            start.elapsed() < LONG,
            "seat {seat}, count {seen}: the waits kept ending with the count unchanged"
        );
    }
}

/// A thread that sleeps on a seat through one mapping wakes when another
/// thread signals the seat through the other: the wake reaches the sleeper
/// by the memory the two addresses share. The signal comes once the sleeper
/// has said it sleeps, so it is in the kernel or about to be.
#[test]
fn a_signal_wakes_a_sleeper_on_the_other_mapping() {
    let Pair { agent, extension } = pair();
    let sleeping = seat_at(1, offset_of!(TLRegionSeat, sleeping));
    thread::scope(|scope| {
        let sleeper = scope.spawn(|| {
            let event = awoken(&extension, 1, 0);
            (event, extension.get(1, Word::Ready))
        });
        let start = Instant::now();
        while peek(&agent, sleeping) == 0 {
            assert!(start.elapsed() < LONG, "the sleeper never slept");
            thread::yield_now();
        }
        agent.set(1, Word::Ready, 48);
        agent.signal(1);
        let (event, ready) = sleeper.join().unwrap();
        assert_eq!((event, ready), (Ok(1), 48));
    });
    assert_eq!(peek(&agent, sleeping), 0);
}

/// A new state wakes the sleepers of every seat.
#[test]
fn a_state_wakes_every_seat() {
    let Pair { agent, extension } = pair();
    let sleeping = |seat| seat_at(seat, offset_of!(TLRegionSeat, sleeping));
    thread::scope(|scope| {
        let sleepers = [0, 1, 2].map(|seat| {
            let extension = &extension;
            scope.spawn(move || {
                let event = awoken(extension, seat, 0);
                (event, extension.state(), extension.error())
            })
        });
        let start = Instant::now();
        while (0..SEATS).any(|seat| peek(&agent, sleeping(seat)) == 0) {
            assert!(start.elapsed() < LONG, "a sleeper never slept");
            thread::yield_now();
        }
        agent.set_state(region::TLRegionStateLost, libc::ENETDOWN as u32);
        for sleeper in sleepers {
            let (event, state, error) = sleeper.join().unwrap();
            assert_eq!(event, Ok(1));
            assert_eq!(
                (state, error),
                (region::TLRegionStateLost, libc::ENETDOWN as u32)
            );
        }
    });
}

/// No signal is lost, whenever it comes: while the waiter still loads the
/// count, between its saying it sleeps and its sleep, or in its sleep. Each
/// round the waiter hands a descriptor over and waits for the next count
/// with one long slice, and the signaller takes the descriptor and signals:
/// in one round after a time that goes, in steps of a tenth of a
/// microsecond, from half the waiter's loads to half as long again, so
/// around the moment the waiter stops loading; in the next as soon as the
/// waiter says it sleeps. A lost wake would hold a round for the slice,
/// which `awoken` fails; each round's own waits have their own guard, so
/// the rounds take as long as the machine needs.
#[test]
fn no_signal_is_lost_around_the_moment_a_waiter_sleeps() {
    const ROUNDS: u32 = 4000;
    let Pair { agent, extension } = pair();
    let sleeping = seat_at(0, offset_of!(TLRegionSeat, sleeping));
    thread::scope(|scope| {
        let waiter = scope.spawn(|| {
            for round in 0..ROUNDS {
                extension
                    .push(Descriptor {
                        operation: OPEN,
                        id: round.into(),
                        ..Default::default()
                    })
                    .unwrap();
                assert_eq!(awoken(&extension, 0, round), Ok(round + 1));
            }
        });
        for round in 0..ROUNDS {
            let start = Instant::now();
            let taken = loop {
                if let Some(taken) = agent.pop().unwrap() {
                    break taken;
                }
                assert!(start.elapsed() < LONG, "round {round} never came");
                std::hint::spin_loop();
            };
            assert_eq!(taken.id, u64::from(round));
            if round % 2 == 0 {
                let pause = region::SPIN / 2 + region::SPIN * (round / 2 % 400) / 400;
                let paused = Instant::now();
                while paused.elapsed() < pause {
                    std::hint::spin_loop();
                }
            } else {
                while peek(&agent, sleeping) == 0 {
                    assert!(start.elapsed() < LONG, "round {round} never slept");
                    std::hint::spin_loop();
                }
            }
            agent.signal(0);
        }
        waiter.join().unwrap();
    });
}

/// While one thread writes anything over the whole head through the
/// extension's mapping, every check of the Agent's either refuses with
/// EPROTO or returns what is within the region: the checks judge their own
/// copies, whatever the memory holds a moment later.
#[test]
fn the_checks_hold_while_the_extension_writes_the_head() {
    let Pair { agent, extension } = pair_of(MANY, 64);
    let stop = AtomicBool::new(false);
    let slab = agent.slab().addr();
    thread::scope(|scope| {
        scope.spawn(|| {
            let mut state = 0x9e37_79b9_7f4a_7c15_u64;
            let mut next = || {
                state ^= state << 13;
                state ^= state >> 7;
                state ^= state << 17;
                state
            };
            let reads =
                [read(384 * CELL), batch(&[1 << 20; 12]), write(1 << 30)].map(|r| record(&r));
            while !stop.load(Ordering::Relaxed) {
                // A valid record, so that the lists are reached, or noise.
                let seat = next() as usize % SEATS;
                extension.put_request(seat, &reads[next() as usize % 3]);
                for _ in 0..64 {
                    let at = next() as usize % (HEAD / 8) * 8;
                    // Small values as often as any, so that many pass.
                    let value = if next() % 2 == 0 {
                        next()
                    } else {
                        next() % 600
                    };
                    scribble(&extension, at, &value.to_ne_bytes());
                }
            }
        });
        let within = |slots: &[region::Slot]| {
            slots.iter().all(|slot| {
                let at = agent.slot(*slot).addr();
                slot.index() < MANY && at >= slab && at + 64 <= slab + MANY as usize * 64
            })
        };
        // The writer stops however the checks below end.
        let _stop = Stop(&stop);
        let start = Instant::now();
        let (mut taken, mut refused) = (0_u32, 0_u32);
        let mut round = 0_u64;
        // Until the writer has left both a record that is taken and one that
        // is refused, and for some time after.
        while round < 20_000 || taken == 0 || refused == 0 {
            assert!(start.elapsed() < LONG, "{taken} taken, {refused} refused");
            round += 1;
            match agent.pop() {
                Ok(None) => {}
                Ok(Some(descriptor)) => {
                    assert!((OPEN..=CANCEL).contains(&descriptor.operation));
                    assert!((descriptor.seat as usize) < SEATS);
                }
                Err(error) => assert_eq!(error, libc::EPROTO),
            }
            let seat = round as usize % SEATS;
            match agent.request(seat) {
                Ok(request) => {
                    match agent.landing(seat, &request, needed(&request)) {
                        Ok(slots) => {
                            assert_eq!(slots.len() as u64, needed(&request));
                            assert!(within(&slots));
                            let unique: HashSet<u16> = indexes(&slots).into_iter().collect();
                            assert_eq!(unique.len(), slots.len());
                            taken += 1;
                        }
                        Err(error) => assert_eq!(error, libc::EPROTO),
                    }
                    match agent.fed(seat, &request, round % 300, 1 + round % 128) {
                        Ok(slots) => assert!(within(&slots)),
                        Err(error) => assert_eq!(error, libc::EPROTO),
                    }
                }
                Err(error) => {
                    assert_eq!(error, libc::EPROTO);
                    refused += 1;
                }
            }
        }
    });
}

/// A request a seat may hold, valid by the cell's rules: a read up to two
/// cells past a seat's list, a batch, or a write.
fn asked() -> impl Strategy<Value = cell::Request> {
    let cells = SEAT_SLOTS as u64;
    prop_oneof![
        2 => (1..=(cells + 2) * CELL).prop_map(read),
        2 => (1..=cells + 2, 0..3_u64).prop_map(|(cells, under)| read(cells * CELL - under)),
        3 => prop::collection::vec(
            prop_oneof![1..=1_u32 << 20, Just(1), Just(CELL as u32), Just(1 << 20)],
            1..=12
        )
        .prop_map(|lengths| batch(&lengths)),
        1 => (1..=1_u64 << 30).prop_map(write),
    ]
}
/// A count of something that should be `right`: mostly that, else near it
/// or anything.
fn count(right: u64) -> impl Strategy<Value = u64> {
    prop_oneof![
        6 => Just(right),
        1 => Just(right.wrapping_sub(1)),
        1 => Just(right.wrapping_add(1)),
        1 => any::<u64>(),
    ]
}
/// A seat's list of slots for a slab of `slots`, a power of two: distinct
/// slots of the slab, then changed in up to three places to any value.
fn listed(slots: u16) -> impl Strategy<Value = Vec<u16>> {
    (
        0..slots,
        (0..slots / 2).prop_map(|half| 2 * half + 1),
        prop::collection::vec((any::<Index>(), any::<u16>()), 0..=3),
        prop::bool::weighted(0.3),
    )
        .prop_map(move |(start, step, changes, change)| {
            let mut list: Vec<u16> = (0..SEAT_SLOTS as u16)
                .map(|index| start.wrapping_add(index.wrapping_mul(step)) % slots)
                .collect();
            if change {
                for (at, value) in changes {
                    let at = at.index(list.len());
                    list[at] = value;
                }
            }
            list
        })
}

crate::property::properties! {
    cases = 512;

    /// Whatever 320 bytes a seat holds, the Agent takes exactly the record
    /// the cell's rules take, and refuses the rest with EPROTO.
    #[test]
    fn any_request_record_is_taken_as_the_cells_rules_say(
        request in asked(),
        changes in prop::collection::vec((any::<Index>(), any::<u8>()), 0..=4),
        noise in prop::option::weighted(0.2, prop::collection::vec(any::<u8>(), REQUEST)),
        seat in 0..SEATS,
    ) {
        let Pair { agent, extension } = pair();
        let mut bytes = record(&request);
        for (at, value) in changes {
            bytes[at.index(REQUEST)] = value;
        }
        if let Some(noise) = noise {
            bytes.copy_from_slice(&noise);
        }
        extension.put_request(seat, &bytes);
        prop_assert_eq!(agent.request(seat), cell::request(&bytes).ok_or(libc::EPROTO));
    }

    /// Whatever slots a seat lists and whatever count its OPEN gives, the
    /// Agent takes the list exactly when the count is the request's cells,
    /// a seat can list them, and each is a slot of the slab listed once;
    /// what it takes is the list, and each slot's address is in the slab.
    #[test]
    fn any_slot_list_is_taken_whole_and_in_the_slab_or_refused(
        (request, count) in asked()
            .prop_flat_map(|request| (Just(request), count(needed(&request)))),
        list in listed(MANY),
        seat in 0..SEATS,
    ) {
        let Pair { agent, extension } = pair_of(MANY, 64);
        extension.put_slots(seat, &list);
        let cells = needed(&request);
        let fits = cells <= SEAT_SLOTS as u64;
        let named = &list[..if fits { cells as usize } else { 0 }];
        let whole = named.iter().all(|slot| *slot < MANY)
            && named.iter().collect::<HashSet<_>>().len() == named.len();
        match agent.landing(seat, &request, count) {
            Ok(slots) => {
                prop_assert!(count == cells && fits && whole);
                prop_assert_eq!(indexes(&slots), named);
                for slot in slots.iter() {
                    let at = agent.slot(*slot).addr() - agent.slab().addr();
                    prop_assert_eq!(at, slot.index() as usize * 64);
                    prop_assert!(HEAD + at + 64 <= agent.bytes());
                }
            }
            Err(error) => {
                prop_assert_eq!(error, libc::EPROTO);
                prop_assert!(!(count == cells && fits && whole));
            }
        }
    }

    /// Whatever a seat's feed holds and whatever cells a FEED covers, the
    /// Agent takes them exactly when the request is a write, the cells are
    /// 1 to 128 of its cells and each one's slot is in the slab; what it
    /// takes is each cell's place in the feed.
    #[test]
    fn any_feed_is_taken_within_its_write_and_the_slab_or_refused(
        request in asked(),
        length in prop_oneof![1..=64 * CELL, 1..=1_u64 << 30],
        feed in prop::collection::vec(
            prop_oneof![3 => 0..SLOTS, 1 => 0..2 * SLOTS, 1 => any::<u16>()],
            SEAT_FEED,
        ),
        from in any::<Index>(),
        first in prop::option::weighted(0.2, any::<u64>()),
        covered in prop_oneof![
            4 => 1..=SEAT_FEED as u64,
            1 => 0..=SEAT_FEED as u64 + 1,
            1 => any::<u64>(),
        ],
        seat in 0..SEATS,
    ) {
        let Pair { agent, extension } = pair();
        let request = if request.operation == READ { write(length) } else { request };
        let cells = 1 + request.length.div_ceil(CELL);
        // A cell of the write, or two past its last, or anything.
        let first = first.unwrap_or(from.index(cells as usize + 2) as u64);
        for (sequence, slot) in feed.iter().enumerate() {
            extension.put_feed(seat, sequence as u64, *slot);
        }
        let end = first.checked_add(covered).filter(|end| *end <= cells);
        let within = request.operation == WRITE
            && (1..=SEAT_FEED as u64).contains(&covered)
            && end.is_some();
        let named: Vec<u16> = if within {
            (first..first + covered)
                .map(|sequence| feed[(sequence % SEAT_FEED as u64) as usize])
                .collect()
        } else {
            vec![]
        };
        let whole = named.iter().all(|slot| *slot < SLOTS);
        match agent.fed(seat, &request, first, covered) {
            Ok(slots) => {
                prop_assert!(within && whole);
                prop_assert_eq!(indexes(&slots), named);
                for slot in slots.iter() {
                    let at = agent.slot(*slot).addr() - agent.slab().addr();
                    prop_assert!(HEAD + at + SLOT <= agent.bytes());
                }
            }
            Err(error) => {
                prop_assert_eq!(error, libc::EPROTO);
                prop_assert!(!(within && whole));
            }
        }
    }

    /// Whatever the ring holds and wherever the tail points, the Agent
    /// takes descriptors only while the tail is 1 to 32 past its own head,
    /// each one exactly as its bytes say, only with an operation and a seat
    /// that are, and refuses with EPROTO at the first that is not, where
    /// its head stays.
    #[test]
    fn any_ring_is_taken_in_order_up_to_its_first_bad_descriptor(
        before in 0..2 * RING,
        ring in prop::collection::vec(
            (
                prop_oneof![8 => OPEN..=CANCEL, 1 => 0..=4_u32, 1 => any::<u32>()],
                prop_oneof![8 => 0..SEATS as u32, 1 => 0..=3_u32, 1 => any::<u32>()],
                any::<u64>(),
                any::<u64>(),
                any::<u64>(),
            ),
            RING,
        ),
        ahead in prop_oneof![
            6 => 0..=RING as u32,
            1 => RING as u32 + 1..=RING as u32 + 2,
            1 => any::<u32>(),
        ],
    ) {
        let Pair { agent, extension } = pair();
        // The Agent's head, anywhere in the ring.
        for index in 0..before {
            extension.push(descriptor(index as u64)).unwrap();
            prop_assert_eq!(agent.pop(), Ok(Some(descriptor(index as u64))));
        }
        let head = before as u32;
        for (place, (operation, seat, id, a, b)) in ring.iter().enumerate() {
            let mut bytes = [0_u8; DESCRIPTOR];
            bytes[..4].copy_from_slice(&operation.to_ne_bytes());
            bytes[4..8].copy_from_slice(&seat.to_ne_bytes());
            bytes[8..16].copy_from_slice(&id.to_ne_bytes());
            bytes[16..24].copy_from_slice(&a.to_ne_bytes());
            bytes[24..].copy_from_slice(&b.to_ne_bytes());
            scribble(&extension, RING_AT + place * DESCRIPTOR, &bytes);
        }
        poke(&extension, TAIL, head.wrapping_add(ahead));
        let mut taken = 0;
        let last = loop {
            match agent.pop() {
                Ok(Some(descriptor)) => {
                    let (operation, seat, id, a, b) = ring[(head + taken) as usize % RING];
                    prop_assert_eq!(descriptor, Descriptor { operation, seat, id, a, b });
                    prop_assert!((OPEN..=CANCEL).contains(&operation) && (seat as usize) < SEATS);
                    taken += 1;
                    prop_assert!(taken <= ahead && ahead <= RING as u32);
                }
                last => break last,
            }
        };
        prop_assert_eq!(peek(&agent, HEAD_WORD), head + taken);
        if last == Ok(None) {
            prop_assert_eq!(taken, ahead);
        } else {
            prop_assert_eq!(last, Err(libc::EPROTO));
            if ahead <= RING as u32 {
                let (operation, seat, ..) = ring[(head + taken) as usize % RING];
                prop_assert!(taken < ahead);
                prop_assert!(!(OPEN..=CANCEL).contains(&operation) || seat as usize >= SEATS);
            } else {
                prop_assert_eq!(taken, 0);
            }
            // It stays refused.
            prop_assert_eq!(agent.pop(), Err(libc::EPROTO));
        }
    }
}

crate::property::properties! {
    cases = 48;

    /// An extension that opens requests on seats the requests before used,
    /// and reads a seat's words only once `serving` is the ID it opened,
    /// never reads what another request left: no flag before its request is
    /// Done, counts that are zero or its request's, and with Done exactly
    /// its request's status, flags, counts and response. The Agent serves
    /// on another thread, as fast as it can, so the extension's loads fall
    /// anywhere among its stores.
    #[test]
    fn a_reader_that_checks_serving_first_reads_only_its_request(
        results in prop::collection::vec(
            (0..SEATS, 0..=200_u32, any::<bool>(), prop::option::of(any::<u8>())),
            1..=120,
        ),
    ) {
        let Pair { agent, extension } = pair();
        let stop = AtomicBool::new(false);
        thread::scope(|scope| -> Result<(), TestCaseError> {
            scope.spawn(|| {
                for (index, (seat, status, refused, response)) in results.iter().enumerate() {
                    let id = index as u64 + 1;
                    let open = loop {
                        if let Some(open) = agent.pop().unwrap() {
                            break open;
                        }
                        if stop.load(Ordering::Relaxed) {
                            return;
                        }
                        std::hint::spin_loop();
                    };
                    assert_eq!((open.seat as usize, open.id), (*seat, id));
                    agent.begin(*seat, id).unwrap();
                    agent.set(*seat, Word::Ready, 3 * id as u32);
                    agent.set(*seat, Word::Taken, 5 * id as u32);
                    let record = response.map(|byte| [byte; RESPONSE]);
                    agent.finish(*seat, *status, *refused, record.as_ref());
                }
            });
            // The Agent's thread ends however the checks below do.
            let _stop = Stop(&stop);
            for (index, (seat, status, refused, response)) in results.iter().enumerate() {
                let (seat, id) = (*seat, index as u64 + 1);
                let open = Descriptor {
                    operation: OPEN,
                    seat: seat as u32,
                    id,
                    ..Default::default()
                };
                prop_assert_eq!(extension.push(open), Ok(()));
                let counts = [3 * id as u32, 5 * id as u32, 0, 0, 0];
                let start = Instant::now();
                loop {
                    prop_assert!(start.elapsed() < LONG, "request {} never ended", id);
                    let (serving, flags, ended, said, record) = said(&extension, seat);
                    if serving != id {
                        // The request the seat served before, or none.
                        prop_assert!(serving < id);
                        std::hint::spin_loop();
                        continue;
                    }
                    if flags & DONE == 0 {
                        prop_assert_eq!(flags, 0);
                        for (said, count) in said.into_iter().zip(counts) {
                            prop_assert!(said == 0 || said == count);
                        }
                        continue;
                    }
                    let expected = DONE
                        | if response.is_some() { RESPONDED } else { 0 }
                        | if *refused { REFUSED } else { 0 };
                    prop_assert_eq!((flags, ended, said), (expected, *status, counts));
                    let sent = response.map_or([0; RESPONSE], |byte| [byte; RESPONSE]);
                    prop_assert_eq!(record, sent);
                    break;
                }
            }
            Ok(())
        })?;
    }
}

/// The names these tests draw fit, whatever the process and the count.
#[test]
fn a_test_name_fits() {
    let longest = format!("/rfs-t{}-{}", u32::MAX, u32::MAX);
    assert!(longest.len() <= region::TLRegionNameBytes as usize);
}

/// The Agent says where the cell of a slab slot is, and the extension reads
/// it: the slot of the link's slab the Agent named, for that slab slot and
/// no other, and the one it named last. A slot the Agent handed no cell for
/// reads as none, and so does one past the slab. The table is the head's,
/// and no slot of the slab is written.
#[test]
fn a_handed_cell_is_where_the_agent_said() {
    let Pair { agent, extension } = pair();
    extension.put_slots(0, &[5, 0, SLOTS - 1]);
    let slots = agent.landing(0, &read(3 * CELL), 3).unwrap();
    for slot in 0..SLOTS {
        assert_eq!(extension.handed(slot), None);
    }
    agent.hand(slots[0], 0);
    agent.hand(slots[2], 4_000);
    assert_eq!(extension.handed(5), Some(0));
    assert_eq!(extension.handed(SLOTS - 1), Some(4_000));
    assert_eq!((extension.handed(0), extension.handed(SLOTS)), (None, None));
    // The next cell under the same slot.
    agent.hand(slots[0], 17);
    assert_eq!(extension.handed(5), Some(17));
    // The entries are 16 bits each, from the table's start.
    assert_eq!(
        peek(&agent, offset_of!(TLRegionHead, cells) + 2 * 4) >> 16,
        18
    );
    // SAFETY: the slab of a live mapping, which nothing writes.
    let slab = unsafe { std::slice::from_raw_parts(agent.slab(), SLOTS as usize * SLOT) };
    assert!(slab.iter().all(|&byte| byte == 0));
}

/// A region has no more slots than the head's table of cells has entries.
#[test]
fn a_region_has_an_entry_for_each_slot() {
    let most = region::TLRegionSlots as u16;
    let name = Name::new();
    assert!(Region::create(&name.0, most, SLOT).is_ok());
    let name = Name::new();
    assert_eq!(
        Region::create(&name.0, most + 1, SLOT).err(),
        Some(libc::EINVAL)
    );
}

/// `landing` validates distinct slots up to the highest slot index a region
/// allows (`TLRegionSlots - 1`), rejects duplicates at the top boundary,
/// and rejects out-of-range indices (including `u16::MAX`) with `EPROTO`.
#[test]
fn landing_checks_duplicates_up_to_max_region_slots() {
    let most = region::TLRegionSlots as u16;
    let Pair { agent, extension } = pair_of(most, SLOT);
    let last = most - 1;
    let distinct = [0, 63, 64, last - 1, last];
    extension.put_slots(0, &distinct);
    let slots = agent
        .landing(
            0,
            &read(distinct.len() as u64 * CELL),
            distinct.len() as u64,
        )
        .unwrap();
    let got: Vec<u16> = slots.iter().map(|slot| slot.index()).collect();
    assert_eq!(got, distinct);

    // Duplicate at the highest valid slot index (`TLRegionSlots - 1`).
    extension.put_slots(0, &[0, last, last]);
    assert_eq!(
        agent.landing(0, &read(3 * CELL), 3).err(),
        Some(libc::EPROTO)
    );

    // Out-of-range indices past `TLRegionSlots` (including `u16::MAX`).
    for bad in [most, u16::MAX] {
        extension.put_slots(0, &[0, bad]);
        assert_eq!(
            agent.landing(0, &read(2 * CELL), 2).err(),
            Some(libc::EPROTO)
        );
    }
}

#[test]
fn kernel_advice_is_optional_bounded_and_superseded() {
    let Pair { agent, extension } = pair();
    let mut h = region::Advice {
        file: 7,
        size: 1 << 30,
        offset: 64 << 20,
        issued_ns: 5,
        path: "parent/résumé".into(),
    };
    assert!(!extension.advice_enabled());
    agent.advice_enable(true);
    let before = agent.advice_sequence();
    extension.publish_advice(Some(&h));
    let seen = agent.wait_advice(before, LONG).unwrap();
    assert_eq!(agent.advice_snapshot(seen), Some(h.clone()));
    assert!(agent.advice_snapshot(before).is_none());
    extension.publish_advice(None);
    assert!(agent.advice_snapshot(seen).is_none());
    assert!(agent.advice_snapshot(agent.advice_sequence()).is_none());
    for name in [
        "",
        "../escape",
        "/root",
        "a/b/..",
        "a\0b",
        &"x".repeat(1024),
    ] {
        h.path = name.into();
        extension.publish_advice(Some(&h));
        assert!(agent.advice_snapshot(agent.advice_sequence()).is_none());
    }
    h.path = "item".into();
    extension.publish_advice(Some(&h));
    agent.advice_enable(false);
    assert!(!extension.advice_enabled());
    assert!(agent.advice_snapshot(agent.advice_sequence()).is_none());
}
