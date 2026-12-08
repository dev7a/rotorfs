//! The shared region across two processes: this one creates a region as the
//! Agent does, and a child maps it by its name as a folder's extension does.
//! The child sleeps on a seat and the parent's signal wakes it; what each
//! writes, in the head and in the slab, the other reads; and the child's
//! descriptors reach the parent through the ring. Every wait has a limit. The
//! binary forks, so it runs alone in its own single-threaded process. The
//! region module is compiled in from its source, so the library carries no
//! test entry point.
use std::{
    ffi::CString,
    mem::offset_of,
    sync::atomic::{AtomicU32, Ordering},
    time::{Duration, Instant},
};

#[macro_use]
#[path = "../src/header.rs"]
mod header;
#[macro_use]
#[path = "../src/layout.rs"]
mod layout;
use rotorfs_core::{cell, protocol};
// The cases use the part of the module that the two processes share.
#[allow(dead_code, unused_imports)]
#[path = "../src/region.rs"]
mod region;
use region::{Descriptor, Region, TLRegionHead, TLRegionSeat, Word};

const HEAD: usize = region::TLRegionHeadBytes as usize;
const SLOTS: u16 = 8;
const SLOT: usize = 256;
/// Longer than either process waits for what must happen at once.
const LONG: Duration = Duration::from_secs(30);
/// The seat the child sleeps on.
const SEAT: usize = 1;

/// A name that is unlinked when the case lets it go, however it ends.
struct Name(CString);
impl Drop for Name {
    fn drop(&mut self) {
        let _ = region::unlink(&self.0);
    }
}

/// Waits for a child and returns the status it exited with, or -1.
fn exit_status(child: libc::pid_t) -> i32 {
    let mut status = 0;
    // SAFETY: our own child and a writable status.
    assert_eq!(unsafe { libc::waitpid(child, &mut status, 0) }, child);
    if libc::WIFEXITED(status) {
        libc::WEXITSTATUS(status)
    } else {
        -1
    }
}

/// Whether the extension says it sleeps on the seat, as the Agent's mapping
/// shows it.
fn sleeping(agent: &Region) -> bool {
    let at = offset_of!(TLRegionHead, seats)
        + SEAT * size_of::<TLRegionSeat>()
        + offset_of!(TLRegionSeat, sleeping);
    // SAFETY: an aligned word of the head, which starts HEAD before the
    // slab, in a live mapping.
    let word = unsafe { &*agent.slab().sub(HEAD).add(at).cast::<AtomicU32>() };
    word.load(Ordering::SeqCst) != 0
}

/// Polls `ready` until it holds, as the Agent's thread polls a ring.
fn poll<T>(what: &str, mut ready: impl FnMut() -> Option<T>) -> T {
    let start = Instant::now();
    loop {
        if let Some(value) = ready() {
            return value;
        }
        assert!(start.elapsed() < LONG, "{what} never came");
        std::hint::spin_loop();
    }
}

/// The extension's end, in the child. It returns the step that failed, or 0.
fn extension(name: &CString, bytes: usize) -> i32 {
    let Ok(region) = Region::open(name, bytes) else {
        return 1;
    };
    if (region.slots(), region.slot_bytes()) != (SLOTS, SLOT) {
        return 2;
    }
    // Tells the Agent the region is mapped.
    let open = Descriptor {
        operation: region::TLRegionOperationOpen,
        seat: SEAT as u32,
        id: 1,
        ..Default::default()
    };
    if region.push(open).is_err() {
        return 3;
    }
    // Sleeps until the Agent's first signal.
    let start = Instant::now();
    let mut event = 0;
    while event == 0 && start.elapsed() < LONG {
        match region.await_event(SEAT, 0, LONG) {
            Ok(now) => event = now,
            Err(_) => return 4,
        }
    }
    let ready = region.get(SEAT, Word::Ready);
    // SAFETY: the first byte of the slab's second slot, in this process's
    // live mapping; the Agent wrote it before its signal.
    let landed = unsafe { region.slab().add(SLOT).read() };
    if (event, ready, landed) != (1, 3, 0x5a) {
        return 5;
    }
    // Answers through the slab and the ring.
    // SAFETY: the last byte of the slab, in this process's live mapping.
    unsafe { region.slab().add(SLOTS as usize * SLOT - 1).write(0xa5) };
    let feed = Descriptor {
        operation: region::TLRegionOperationFeed,
        seat: SEAT as u32,
        id: 1,
        a: u64::from(ready),
        b: u64::from(landed),
    };
    if region.push(feed).is_err() {
        return 6;
    }
    // Sleeps until the region's last state.
    let start = Instant::now();
    while event == 1 && start.elapsed() < LONG {
        match region.await_event(SEAT, 1, LONG) {
            Ok(now) => event = now,
            Err(_) => return 7,
        }
    }
    if (event, region.state(), region.error()) != (2, region::TLRegionStateLost, 57) {
        return 8;
    }
    0
}

/// A signal through the Agent's mapping wakes a thread of another process
/// that sleeps on the seat through its own mapping, and each process reads
/// what the other wrote.
fn wake_across_processes() {
    let name = Name(CString::new(format!("/rfs-p{}", std::process::id())).unwrap());
    let agent = Region::create(&name.0, SLOTS, SLOT).unwrap();
    // SAFETY: this process is single-threaded; the child runs the
    // extension's end over its own mapping and exits.
    let child = unsafe { libc::fork() };
    assert!(child >= 0);
    if child == 0 {
        // SAFETY: a plain timer for this child; its default action ends a
        // child that is stuck.
        unsafe { libc::alarm(120) };
        let status = extension(&name.0, agent.bytes());
        // SAFETY: leave the child without running the parent's destructors.
        unsafe { libc::_exit(status) };
    }
    let open = poll("the child's OPEN", || agent.pop().unwrap());
    assert_eq!(
        (open.operation, open.seat, open.id),
        (region::TLRegionOperationOpen, SEAT as u32, 1)
    );
    // The child has mapped the region: its name can go.
    assert_eq!(region::unlink(&name.0), Ok(()));

    // The child says it sleeps: it is in the kernel or about to be.
    poll("the child's first sleep", || sleeping(&agent).then_some(()));
    // SAFETY: the first byte of the slab's second slot, in this process's
    // live mapping; the child reads it after the signal below.
    unsafe { agent.slab().add(SLOT).write(0x5a) };
    agent.set(SEAT, Word::Ready, 3);
    agent.signal(SEAT);

    let feed = poll("the child's FEED", || agent.pop().unwrap());
    assert_eq!(
        (feed.operation, feed.seat, feed.a, feed.b),
        (region::TLRegionOperationFeed, SEAT as u32, 3, 0x5a)
    );
    // SAFETY: the last byte of the slab, in this process's live mapping; the
    // child wrote it before its FEED.
    let answered = unsafe { agent.slab().add(SLOTS as usize * SLOT - 1).read() };
    assert_eq!(answered, 0xa5);

    poll("the child's second sleep", || {
        sleeping(&agent).then_some(())
    });
    agent.set_state(region::TLRegionStateLost, 57);
    assert_eq!(exit_status(child), 0, "the step of the child that failed");
    assert_eq!(agent.pop(), Ok(None));
}

fn main() {
    let start = Instant::now();
    wake_across_processes();
    // Both sleeps ended by their wakes, not by their slices.
    assert!(
        start.elapsed() < LONG,
        "a wake was lost: {:?}",
        start.elapsed()
    );
    println!("region processes: wake_across_processes ... ok");
}
